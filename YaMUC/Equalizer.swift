import Foundation
import AVFoundation
import Accelerate
import MediaToolbox
import Observation
import os

struct EqPreset: Identifiable { let id: String; let title: String; let gains: [Float] }

/// Equalizer settings (off by default), the same five points and presets as on Android.
@MainActor @Observable
final class Equalizer {
    static let freqs: [Double] = [60, 230, 910, 3600, 14000]
    static let maxDB: Float = 12
    static let presets: [EqPreset] = [
        EqPreset(id: "flat", title: "Обычный", gains: [0, 0, 0, 0, 0]),
        EqPreset(id: "bass", title: "Больше баса", gains: [6, 4, 0, 0, 0]),
        EqPreset(id: "vocal", title: "Вокал", gains: [-2, -1, 3, 4, 2]),
        EqPreset(id: "hiphop", title: "Хип-хоп", gains: [5, 4, 0, 1, 3]),
        EqPreset(id: "rock", title: "Рок", gains: [5, 3, -1, 3, 5]),
        EqPreset(id: "pop", title: "Поп", gains: [-1, 2, 4, 2, -1]),
        EqPreset(id: "electro", title: "Электроника", gains: [5, 3, 0, 2, 5]),
        EqPreset(id: "acoustic", title: "Акустика", gains: [3, 1, 1, 2, 3]),
        EqPreset(id: "night", title: "Ночью", gains: [-4, -2, 0, 1, 1]),
    ]

    private(set) var enabled: Bool
    private(set) var preset: String
    private(set) var gains: [Float]
    private let defaults = UserDefaults.standard

    init() {
        enabled = defaults.bool(forKey: "eqEnabled")
        preset = defaults.string(forKey: "eqPreset") ?? "flat"
        let g = (defaults.array(forKey: "eqGains") as? [NSNumber])?.map(\.floatValue)
        gains = g?.count == 5 ? g! : [0, 0, 0, 0, 0]
        publish()
    }

    var title: String { enabled ? Self.presets.first { $0.id == preset }?.title ?? "Свой" : "Выключен — звук как в оригинале" }

    func setEnabled(_ on: Bool) { enabled = on; save() }
    func choose(_ p: EqPreset) { preset = p.id; gains = p.gains; enabled = true; save() }
    func setGain(_ band: Int, _ db: Float) {
        gains[band] = min(Self.maxDB, max(-Self.maxDB, db)); preset = "custom"; enabled = true; save()
    }

    private func save() {
        defaults.set(enabled, forKey: "eqEnabled"); defaults.set(preset, forKey: "eqPreset"); defaults.set(gains, forKey: "eqGains")
        publish()
    }

    private func publish() { EQParams.shared.set(enabled: enabled, gains: gains) }

    /// An audio mix that runs the item's sound through the equalizer (it does nothing while the equalizer is off).
    nonisolated static func audioMix(for item: AVPlayerItem, bass: BassKnob? = nil) async -> AVAudioMix? {
        guard let track = try? await item.asset.loadTracks(withMediaType: .audio).first else { return nil }
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0, clientInfo: bass.map { Unmanaged.passRetained($0).toOpaque() },
            init: { _, info, storage in
                // The knob was retained for the tap above; the processor owns it from here.
                let knob = info.map { Unmanaged<BassKnob>.fromOpaque($0).takeRetainedValue() }
                storage.pointee = Unmanaged.passRetained(EQProcessor(bass: knob)).toOpaque()
            },
            finalize: { tap in Unmanaged<EQProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, format in
                Unmanaged<EQProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().prepare(format.pointee)
            },
            unprepare: nil,
            process: { tap, frames, _, buffers, framesOut, flagsOut in
                var range = CMTimeRange.invalid
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, &range, framesOut) == noErr else { return }
                let t = range.start.seconds
                Unmanaged<EQProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                    .process(buffers, Int(framesOut.pointee), time: t.isFinite ? t : nil)
            })
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr, let tap else { return nil }
        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        return mix
    }
}

/// The settings as the audio thread reads them: a version number tells each tap to recompute.
final class EQParams: @unchecked Sendable {
    static let shared = EQParams()
    private var lock = os_unfair_lock()
    private var enabled = false
    private var gains: [Float] = [0, 0, 0, 0, 0]
    private(set) var version = 0

    func set(enabled: Bool, gains: [Float]) {
        os_unfair_lock_lock(&lock); self.enabled = enabled; self.gains = gains; version &+= 1; os_unfair_lock_unlock(&lock)
    }

    /// Never blocks the audio thread: nil when the settings are being written right now.
    func tryRead() -> (Bool, [Float], Int)? {
        guard os_unfair_lock_trylock(&lock) else { return nil }
        defer { os_unfair_lock_unlock(&lock) }
        return (enabled, gains, version)
    }
}

/// Five biquads (low shelf, three peaks, high shelf) per channel, on the player's float audio.
final class EQProcessor {
    private struct Coef { var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0 }
    private struct State { var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0 }
    private var coefs = [Coef](repeating: Coef(), count: 5)
    private var states: [[State]] = []
    private var sampleRate = 44100.0
    private var interleaved = false
    private var channels = 2
    private var version = -1
    private var on = false
    private var preamp: Float = 1
    private var isFloat = true
    private let knob: BassKnob?
    private var cur = BassKnob.Knobs()
    private var trim: Float = 1
    private var fade: BassKnob.Fade?
    /// The isolator's crossovers: two Linkwitz–Riley pairs (two Butterworth stages each) at 200 Hz and 2.5 kHz.
    private var lpCoef = Coef(), hiCoef = Coef()
    private var xStates: [[State]] = []
    private var hpCoef = Coef()
    private var hpStates: [State] = []
    private var echo: [[Float]] = []
    private var echoAt = 0
    private var echoEnergy: Float = 0
    /// The DJ effects' memory: the last 4 seconds of the track as it leaves the filter, the slice a beat repeat loops
    /// (where it starts in that memory, its length and how far it has played), where a tape stop reads (it falls
    /// behind as the tape slows) and how far the gate has walked and how open it is, per channel.
    private var cap: [[Float]] = []
    private var capAt = 0
    private var repFrom = 0, repLen = 0, repPhase = 0, repMix: Float = 0
    private var tapePos = 0.0, tapeOn = false
    private var gateLen = 0, gateN = 0, gateGain: [Float] = []
    /// A sample or a filter went off the numbers (NaN or infinite): the filters start again from silence. Without this
    /// one bad value stays in a filter's memory for good and the track plays on as a flat, silent line.
    private var broken = false
    private var repairs = 0

    init(bass: BassKnob? = nil) { knob = bass }

    func prepare(_ f: AudioStreamBasicDescription) {
        sampleRate = f.mSampleRate > 0 ? f.mSampleRate : 44100
        interleaved = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        isFloat = f.mFormatFlags & kAudioFormatFlagIsFloat != 0 && f.mBitsPerChannel == 32
        channels = max(1, Int(f.mChannelsPerFrame))
        states = Array(repeating: Array(repeating: State(), count: 5), count: channels)
        xStates = Array(repeating: Array(repeating: State(), count: 4), count: channels)
        hpStates = Array(repeating: State(), count: channels)
        lpCoef = Self.lowPass(hz: 200, rate: sampleRate); hiCoef = Self.highPass(hz: 2500, rate: sampleRate)
        hpCoef = Self.highPass(hz: Double(cur.highPassHz), rate: sampleRate)
        echo = Array(repeating: [Float](repeating: 0, count: Int(sampleRate * 1.6)), count: channels)
        echoAt = 0
        cap = Array(repeating: [Float](repeating: 0, count: Int(sampleRate * 4)), count: channels)
        capAt = 0; repLen = 0; repMix = 0; tapeOn = false; gateLen = 0
        gateGain = Array(repeating: 1, count: channels)
        version = -1
    }

    /// `time`: the track's time at the first frame, when known (for a fade on the track's clock).
    func process(_ list: UnsafeMutablePointer<AudioBufferList>, _ frames: Int, time: Double? = nil) {
        if let (enabled, gains, v) = EQParams.shared.tryRead(), v != version {
            version = v
            on = enabled && gains.contains { $0 != 0 }
            for i in 0..<5 { coefs[i] = Self.coef(band: i, db: Double(gains[i]), rate: sampleRate) }
            // Turned down by the biggest boost, so a boosted band of a loud track is not cut off at full scale.
            preamp = Float(pow(10, -Double(max(0, gains.max() ?? 0)) / 20))
        }
        guard isFloat, frames > 0 else { return }
        let peakIn = knob != nil ? Self.peak(list) : 0
        defer {
            let (level, bad) = Self.scan(list)
            if bad || broken { broken = false; repairs += 1; resetFilters(); Self.zero(list) }
            knob?.report(inn: peakIn, out: bad ? 0 : level, repairs: repairs)
        }
        if let knob {
            let read = knob.tryRead()
            if let read { fade = read.1 }
            deck(list, frames, target: read?.0 ?? cur, time: time)
        }
        guard on else { return }
        let abl = UnsafeMutableAudioBufferListPointer(list)
        for (bi, buf) in abl.enumerated() {
            guard let raw = buf.mData else { continue }
            let p = raw.assumingMemoryBound(to: Float.self)
            if interleaved {
                let ch = Int(buf.mNumberChannels)
                for c in 0..<min(ch, states.count) { run(p + c, stride: ch, frames: frames, channel: c) }
            } else if bi < states.count {
                run(p, stride: 1, frames: frames, channel: bi)
            }
        }
    }

    private func run(_ p: UnsafeMutablePointer<Float>, stride: Int, frames: Int, channel: Int) {
        for b in 0..<5 {
            let k = coefs[b]
            var s = states[channel][b]
            var i = 0
            for _ in 0..<frames {
                let x = Double(p[i])
                let y = k.b0 * x + k.b1 * s.x1 + k.b2 * s.x2 - k.a1 * s.y1 - k.a2 * s.y2
                s.x2 = s.x1; s.x1 = x; s.y2 = s.y1; s.y1 = y
                p[i] = Float(y)
                i += stride
            }
            states[channel][b] = s
        }
        // The headroom for the boosts (preamp), then full scale as a last guard. (A value off the numbers is not clipped to full scale.)
        var i = 0
        let pre = preamp
        for _ in 0..<frames { let v = p[i] * pre; if v.isFinite { p[i] = max(-1, min(1, v)) } else { p[i] = 0; broken = true }; i += stride }
    }

    /// The automix's DJ controls on this item: an isolator (low, mid and high bands), the filter (high-pass), the
    /// track itself (dry), an echo and the level. Each glides to where the knob says (a band all the way in 60 ms,
    /// the filter in octaves, levels in 30 ms, the level in 200 ms). Same as the Android app's.
    private func deck(_ list: UnsafeMutablePointer<AudioBufferList>, _ frames: Int, target: BassKnob.Knobs, time: Double?) {
        let dt = Double(frames) / sampleRate
        if cur.highPassHz != target.highPassHz {
            if target.highPassHz <= 0 { cur.highPassHz = cur.highPassHz < 25 ? 0 : cur.highPassHz * Float(exp(-dt / 0.05)) }
            else if cur.highPassHz <= 0 { cur.highPassHz = 20 }
            else {
                let k = Float(exp(log(Double(target.highPassHz / cur.highPassHz)) * min(1, dt / 0.04)))
                cur.highPassHz = abs(target.highPassHz - cur.highPassHz * k) < 1 ? target.highPassHz : cur.highPassHz * k
            }
            hpCoef = Self.highPass(hz: Double(cur.highPassHz), rate: sampleRate)
        }
        func glide(_ a: Float, _ b: Float, _ secs: Double) -> Float { let l = Float(dt / secs); return a + max(-l, min(l, b - a)) }
        let b0 = (cur.low, cur.mid, cur.high)
        cur.low = glide(cur.low, target.low, 0.06); cur.mid = glide(cur.mid, target.mid, 0.06); cur.high = glide(cur.high, target.high, 0.06)
        let t0 = trim
        trim = glide(trim, powf(10, min(12, max(-24, target.trimDB)) / 20), 0.2)
        let d0 = cur.dry, s0 = cur.echoSend
        let d1 = glide(d0, target.dry, 0.03), s1 = glide(s0, target.echoSend, 0.03)
        cur.dry = d1; cur.echoSend = s1; cur.echoSec = target.echoSec
        let echoOn = s0 > 0 || s1 > 0 || echoEnergy > 1e-7
        let split = b0 != (1, 1, 1) || (cur.low, cur.mid, cur.high) != (1, 1, 1)
        // The fade on the track's clock: x = 0…1 across it, per frame (x0 + n·dx), and whether it touches this buffer.
        var fx0 = 0.0, fdx = 0.0, fOut = true, fading = false
        if let f = fade, let time {
            let span = max(1e-4, f.to - f.from)
            fx0 = (time - f.from) / span; fdx = 1 / (sampleRate * span); fOut = f.out
            let x1 = fx0 + fdx * Double(frames)
            fading = f.out ? x1 > 0 : fx0 < 1
        }
        let size = echo.first?.count ?? 1
        let delay = max(1, min(size - 1, Int(Double(cur.echoSec) * sampleRate)))
        // The effects. A beat repeat loops the slice that has just played (the script switches it on a beat, so the
        // slice is the last beat, half beat…); a new length takes a new slice. A tape stop reads the memory slower
        // and slower, so the pitch falls with it. A gate cuts in steps counted from the moment it starts.
        let csize = cap.first?.count ?? 1
        let wantRep = target.repeatSec > 0 ? max(64, min(csize / 2, Int(Double(target.repeatSec) * sampleRate))) : 0
        if wantRep > 0 && wantRep != repLen { repFrom = (capAt - wantRep + csize) % csize; repLen = wantRep; repPhase = 0 }
        let rm0 = repMix
        repMix = glide(repMix, wantRep > 0 ? 1 : 0, 0.005)
        let rm1 = repMix
        if rm1 == 0 && wantRep == 0 { repLen = 0 }
        let repOn = repLen > 0 && (rm0 > 0 || rm1 > 0)
        let ts0 = cur.tapeStop, ts1 = target.tapeStop
        cur.tapeStop = ts1
        if ts1 > 0 && !tapeOn { tapeOn = true; tapePos = Double(capAt) }
        if ts1 <= 0 && ts0 <= 0 { tapeOn = false }
        let tapeRun = tapeOn
        let wantGate = target.gateSec > 0 ? max(32, Int(Double(target.gateSec) * sampleRate)) : 0
        if wantGate != gateLen { gateLen = wantGate; gateN = 0 }
        let gd0 = cur.gateDepth, gd1 = glide(cur.gateDepth, gateLen > 0 ? target.gateDepth : 0, 0.05)
        cur.gateDepth = gd1; cur.gateSec = target.gateSec; cur.repeatSec = target.repeatSec
        let gateOn = gateLen > 0 || gd0 > 0 || gd1 > 0
        let gateK = Float(1 - exp(-1 / (0.002 * sampleRate)))
        let capStart = capAt, repStart = repPhase, tapeStart = tapePos
        var capEnd = capAt, tapeEnd = tapePos
        var energy: Float = 0
        let abl = UnsafeMutableAudioBufferListPointer(list)
        let startAt = echoAt // every channel walks the echo from the same place
        let lp = lpCoef, hc = hiCoef, h = hpCoef
        for (bi, buf) in abl.enumerated() {
            guard let raw = buf.mData else { continue }
            let p = raw.assumingMemoryBound(to: Float.self)
            let ch = interleaved ? Int(buf.mNumberChannels) : 1
            for c in 0..<ch {
                let channel = interleaved ? c : bi
                guard channel < xStates.count else { continue }
                var xs = xStates[channel], hs = hpStates[channel]
                var at = startAt
                var ca = capStart, tp = tapeStart, gg = channel < gateGain.count ? gateGain[channel] : 1
                var i = c
                for n in 0..<frames {
                    let g = Float(n + 1) / Float(frames)
                    let x = Double(p[i])
                    // Low and high from the crossovers (always run, so they are settled when a band moves); the mid is
                    // what is left: all bands at 1 is the sound itself.
                    let lo = Self.run(lp, &xs[1], Self.run(lp, &xs[0], x)), hi = Self.run(hc, &xs[3], Self.run(hc, &xs[2], x))
                    var y = x
                    if split {
                        let gl = Double(b0.0 + (cur.low - b0.0) * g), gm = Double(b0.1 + (cur.mid - b0.1) * g), gh = Double(b0.2 + (cur.high - b0.2) * g)
                        y = gl * lo + gm * (x - lo - hi) + gh * hi
                    }
                    if cur.highPassHz > 0 { y = Self.run(h, &hs, y) }
                    if channel < cap.count {
                        // The memory keeps what the track plays; while a slice loops it holds still, so the slice stays.
                        if !repOn { cap[channel][ca] = Float(y) }
                        if tapeRun {
                            let p = tp.truncatingRemainder(dividingBy: Double(csize)), i0 = Int(p), f = Float(p - Double(i0))
                            let a = cap[channel][i0], b = cap[channel][(i0 + 1) % csize]
                            let k = Double(ts0 + (ts1 - ts0) * g)
                            // The tape slows the way a deck's platter does: slow at first, then quickly to a stop.
                            let speed = max(0, 1 - k * k)
                            y = Double((a + (b - a) * f) * Float(max(0, 1 - k)).squareRoot())
                            tp += speed
                        }
                        if repOn {
                            let j = (repStart + n) % repLen
                            // A few milliseconds at each end of the slice are faded, so the loop does not click.
                            let edge = Float(min(j, repLen - 1 - j)) / 96
                            let r = cap[channel][(repFrom + j) % csize] * min(1, edge)
                            let m = rm0 + (rm1 - rm0) * g
                            y = y * Double(1 - m) + Double(r * m)
                        }
                        if !repOn { ca += 1; if ca >= csize { ca = 0 } }
                    }
                    if gateOn {
                        let open: Float = gateLen > 0 ? ((gateN + n) % gateLen < gateLen / 2 ? 1 : 0) : 1
                        let depth = gd0 + (gd1 - gd0) * g
                        gg += ((1 - depth * (1 - open)) - gg) * gateK
                        y *= Double(gg)
                    }
                    var o = Float(y) * (d0 + (d1 - d0) * g) * (t0 + (trim - t0) * g)
                    if echoOn, channel < echo.count {
                        let r = at - delay
                        let e = echo[channel][r < 0 ? r + size : r]
                        echo[channel][at] = Float(y) * (s0 + (s1 - s0) * g) + e * 0.5
                        energy += e * e
                        o += e * 0.8
                        at += 1; if at >= size { at = 0 }
                    }
                    if fading {
                        let x = Float(min(1, max(0, fx0 + fdx * Double(n))))
                        o *= fOut ? 1 - x : x
                    }
                    p[i] = o
                    i += ch
                }
                if !(xs[1].y1.isFinite && xs[3].y1.isFinite && hs.y1.isFinite) { broken = true }
                xStates[channel] = xs; hpStates[channel] = hs
                if echoOn { echoAt = at }
                capEnd = ca; tapeEnd = tp
                if channel < gateGain.count { gateGain[channel] = gg }
            }
        }
        if echoOn { echoEnergy = energy / Float(max(1, frames * channels)) }
        capAt = capEnd; tapePos = tapeEnd
        if repLen > 0 { repPhase = (repPhase + frames) % repLen }
        if gateLen > 0 { gateN = (gateN + frames) % gateLen }
    }

    @inline(__always) private static func run(_ k: Coef, _ s: inout State, _ x: Double) -> Double {
        let y = k.b0 * x + k.b1 * s.x1 + k.b2 * s.x2 - k.a1 * s.y1 - k.a2 * s.y2
        s.x2 = s.x1; s.x1 = x; s.y2 = s.y1; s.y1 = y
        return y
    }

    private static func lowPass(hz: Double, rate: Double) -> Coef {
        let w = 2 * Double.pi * min(hz, rate * 0.45) / rate, cw = cos(w), alpha = sin(w) / (2 * 0.70710678)
        let a0 = 1 + alpha
        return Coef(b0: (1 - cw) / 2 / a0, b1: (1 - cw) / a0, b2: (1 - cw) / 2 / a0, a1: -2 * cw / a0, a2: (1 - alpha) / a0)
    }

    /// Every filter and the echo back to silence.
    private func resetFilters() {
        for c in states.indices { for b in states[c].indices { states[c][b] = State() } }
        for c in xStates.indices { for b in xStates[c].indices { xStates[c][b] = State() } }
        for c in hpStates.indices { hpStates[c] = State() }
        for c in echo.indices { for j in echo[c].indices { echo[c][j] = 0 } }
        echoEnergy = 0
        for c in cap.indices { for j in cap[c].indices { cap[c][j] = 0 } }
        repLen = 0; repMix = 0; tapeOn = false
        for c in gateGain.indices { gateGain[c] = 1 }
    }

    private static func zero(_ list: UnsafeMutablePointer<AudioBufferList>) {
        for buf in UnsafeMutableAudioBufferListPointer(list) { if let raw = buf.mData { memset(raw, 0, Int(buf.mDataByteSize)) } }
    }

    /// How far the sound swings (the loudest sample away from the buffer's mean: a flat line, even at full scale, is
    /// silence) and whether any sample is off the numbers.
    private static func scan(_ list: UnsafeMutablePointer<AudioBufferList>) -> (Float, Bool) {
        var m: Float = 0, bad = false
        for buf in UnsafeMutableAudioBufferListPointer(list) {
            guard let raw = buf.mData else { continue }
            let p = raw.assumingMemoryBound(to: Float.self), n = Int(buf.mDataByteSize) / 4
            guard n > 0 else { continue }
            var sum: Float = 0
            for i in 0..<n { let v = p[i]; if v.isFinite { sum += v } else { bad = true } }
            if bad { continue }
            let mean = sum / Float(n)
            var lo = Float.greatestFiniteMagnitude, hi = -Float.greatestFiniteMagnitude
            vDSP_minv(p, 1, &lo, vDSP_Length(n)); vDSP_maxv(p, 1, &hi, vDSP_Length(n))
            m = max(m, max(hi - mean, mean - lo))
        }
        return (m, bad)
    }

    /// The loudest sample of the buffers.
    private static func peak(_ list: UnsafeMutablePointer<AudioBufferList>) -> Float {
        var m: Float = 0
        for buf in UnsafeMutableAudioBufferListPointer(list) {
            guard let raw = buf.mData else { continue }
            var v: Float = 0
            vDSP_maxmgv(raw.assumingMemoryBound(to: Float.self), 1, &v, vDSP_Length(Int(buf.mDataByteSize) / 4))
            m = max(m, v)
        }
        return m
    }

    private static func highPass(hz: Double, rate: Double) -> Coef {
        if hz <= 0 { return Coef() }
        let w = 2 * Double.pi * min(hz, rate * 0.45) / rate, cw = cos(w), alpha = sin(w) / (2 * 0.707)
        let a0 = 1 + alpha
        return Coef(b0: (1 + cw) / 2 / a0, b1: -(1 + cw) / a0, b2: (1 + cw) / 2 / a0, a1: -2 * cw / a0, a2: (1 - alpha) / a0)
    }

    /// RBJ cookbook filters at the five points.
    private static func coef(band: Int, db: Double, rate: Double) -> Coef {
        let f = min(Equalizer.freqs[band], rate * 0.45)
        let a = pow(10, db / 40), w = 2 * Double.pi * f / rate, cw = cos(w), sw = sin(w)
        var c = Coef()
        if band == 0 || band == 4 {
            let alpha = sw / 2 * sqrt(2.0)
            let sa = 2 * sqrt(a) * alpha
            var b0, b1, b2, a0, a1, a2: Double
            if band == 0 {
                b0 = a * ((a + 1) - (a - 1) * cw + sa); b1 = 2 * a * ((a - 1) - (a + 1) * cw); b2 = a * ((a + 1) - (a - 1) * cw - sa)
                a0 = (a + 1) + (a - 1) * cw + sa; a1 = -2 * ((a - 1) + (a + 1) * cw); a2 = (a + 1) + (a - 1) * cw - sa
            } else {
                b0 = a * ((a + 1) + (a - 1) * cw + sa); b1 = -2 * a * ((a - 1) + (a + 1) * cw); b2 = a * ((a + 1) + (a - 1) * cw - sa)
                a0 = (a + 1) - (a - 1) * cw + sa; a1 = 2 * ((a - 1) - (a + 1) * cw); a2 = (a + 1) - (a - 1) * cw - sa
            }
            c = Coef(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
        } else {
            let alpha = sw / (2 * 1.1)
            let a0 = 1 + alpha / a
            c = Coef(b0: (1 + alpha * a) / a0, b1: -2 * cw / a0, b2: (1 - alpha * a) / a0, a1: -2 * cw / a0, a2: (1 - alpha / a) / a0)
        }
        return c
    }
}
