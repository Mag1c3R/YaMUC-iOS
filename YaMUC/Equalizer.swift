import Foundation
import AVFoundation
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
    private var isFloat = true
    private let knob: BassKnob?
    private var cur = BassKnob.Knobs()
    private var fade: BassKnob.Fade?
    private var bassCoef = Coef()
    private var bassStates: [State] = []
    private var hpCoef = Coef()
    private var hpStates: [State] = []
    private var echo: [[Float]] = []
    private var echoAt = 0
    private var echoEnergy: Float = 0

    init(bass: BassKnob? = nil) { knob = bass }

    func prepare(_ f: AudioStreamBasicDescription) {
        sampleRate = f.mSampleRate > 0 ? f.mSampleRate : 44100
        interleaved = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        isFloat = f.mFormatFlags & kAudioFormatFlagIsFloat != 0 && f.mBitsPerChannel == 32
        channels = max(1, Int(f.mChannelsPerFrame))
        states = Array(repeating: Array(repeating: State(), count: 5), count: channels)
        bassStates = Array(repeating: State(), count: channels)
        hpStates = Array(repeating: State(), count: channels)
        bassCoef = Self.shelf(db: Double(cur.lowDB), rate: sampleRate)
        hpCoef = Self.highPass(hz: Double(cur.highPassHz), rate: sampleRate)
        echo = Array(repeating: [Float](repeating: 0, count: Int(sampleRate * 1.6)), count: channels)
        echoAt = 0
        version = -1
    }

    /// `time`: the track's time at the first frame, when known (for a fade on the track's clock).
    func process(_ list: UnsafeMutablePointer<AudioBufferList>, _ frames: Int, time: Double? = nil) {
        if let (enabled, gains, v) = EQParams.shared.tryRead(), v != version {
            version = v
            on = enabled && gains.contains { $0 != 0 }
            for i in 0..<5 { coefs[i] = Self.coef(band: i, db: Double(gains[i]), rate: sampleRate) }
        }
        guard isFloat, frames > 0 else { return }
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
        // A little headroom so boosted bands do not clip.
        var i = 0
        for _ in 0..<frames { p[i] = max(-1, min(1, p[i])); i += stride }
    }

    /// The automix's DJ controls on this item: bass (low shelf), filter (high-pass), the track itself (dry) and an
    /// echo. Each glides to where the knob says (bass 26 dB in 60 ms, filter in octaves, levels in 30 ms).
    private func deck(_ list: UnsafeMutablePointer<AudioBufferList>, _ frames: Int, target: BassKnob.Knobs, time: Double?) {
        let dt = Double(frames) / sampleRate
        if cur.lowDB != target.lowDB {
            let step = Float(26 * dt / 0.06)
            cur.lowDB = abs(target.lowDB - cur.lowDB) <= step ? target.lowDB : cur.lowDB + (target.lowDB > cur.lowDB ? step : -step)
            bassCoef = Self.shelf(db: Double(cur.lowDB), rate: sampleRate)
        }
        if cur.highPassHz != target.highPassHz {
            if target.highPassHz <= 0 { cur.highPassHz = cur.highPassHz < 25 ? 0 : cur.highPassHz * Float(exp(-dt / 0.05)) }
            else if cur.highPassHz <= 0 { cur.highPassHz = 20 }
            else {
                let k = Float(exp(log(Double(target.highPassHz / cur.highPassHz)) * min(1, dt / 0.04)))
                cur.highPassHz = abs(target.highPassHz - cur.highPassHz * k) < 1 ? target.highPassHz : cur.highPassHz * k
            }
            hpCoef = Self.highPass(hz: Double(cur.highPassHz), rate: sampleRate)
        }
        let d0 = cur.dry, s0 = cur.echoSend
        let lim = Float(dt / 0.03)
        let d1 = d0 + max(-lim, min(lim, target.dry - d0)), s1 = s0 + max(-lim, min(lim, target.echoSend - s0))
        cur.dry = d1; cur.echoSend = s1; cur.echoSec = target.echoSec
        let echoOn = s0 > 0 || s1 > 0 || echoEnergy > 1e-7
        // The fade on the track's clock: its gain at this buffer's first frame, and its step per frame.
        // The fade on the track's clock: x = 0…1 across it, per frame (x0 + n·dx), and whether it touches this buffer.
        var fx0 = 0.0, fdx = 0.0, fOut = true, fading = false
        if let f = fade, let time {
            let span = max(1e-4, f.to - f.from)
            fx0 = (time - f.from) / span; fdx = 1 / (sampleRate * span); fOut = f.out
            let x1 = fx0 + fdx * Double(frames)
            fading = f.out ? x1 > 0 : fx0 < 1
        }
        let identity = cur.lowDB == 0 && cur.highPassHz == 0 && d0 == 1 && d1 == 1 && !echoOn && !fading
        if identity { return }
        let size = echo.first?.count ?? 1
        let delay = max(1, min(size - 1, Int(Double(cur.echoSec) * sampleRate)))
        var energy: Float = 0
        let abl = UnsafeMutableAudioBufferListPointer(list)
        let startAt = echoAt // every channel walks the echo from the same place
        for (bi, buf) in abl.enumerated() {
            guard let raw = buf.mData else { continue }
            let p = raw.assumingMemoryBound(to: Float.self)
            let ch = interleaved ? Int(buf.mNumberChannels) : 1
            for c in 0..<ch {
                let channel = interleaved ? c : bi
                guard channel < bassStates.count else { continue }
                let k = bassCoef, h = hpCoef
                var st = bassStates[channel], hs = hpStates[channel]
                var at = startAt
                var i = c
                for n in 0..<frames {
                    let x = Double(p[i])
                    var y = k.b0 * x + k.b1 * st.x1 + k.b2 * st.x2 - k.a1 * st.y1 - k.a2 * st.y2
                    st.x2 = st.x1; st.x1 = x; st.y2 = st.y1; st.y1 = y
                    if cur.highPassHz > 0 {
                        let z = h.b0 * y + h.b1 * hs.x1 + h.b2 * hs.x2 - h.a1 * hs.y1 - h.a2 * hs.y2
                        hs.x2 = hs.x1; hs.x1 = y; hs.y2 = hs.y1; hs.y1 = z
                        y = z
                    }
                    let g = Float(n + 1) / Float(frames)
                    var o = Float(y) * (d0 + (d1 - d0) * g)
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
                bassStates[channel] = st; hpStates[channel] = hs
                if echoOn { echoAt = at }
            }
        }
        if echoOn { echoEnergy = energy / Float(max(1, frames * channels)) }
    }

    private static func highPass(hz: Double, rate: Double) -> Coef {
        if hz <= 0 { return Coef() }
        let w = 2 * Double.pi * min(hz, rate * 0.45) / rate, cw = cos(w), alpha = sin(w) / (2 * 0.707)
        let a0 = 1 + alpha
        return Coef(b0: (1 + cw) / 2 / a0, b1: -(1 + cw) / a0, b2: (1 + cw) / 2 / a0, a1: -2 * cw / a0, a2: (1 - alpha) / a0)
    }

    private static func shelf(db: Double, rate: Double) -> Coef {
        if db == 0 { return Coef() }
        let a = pow(10, db / 40), w = 2 * Double.pi * 180 / rate, cw = cos(w)
        let sa = 2 * sqrt(a) * sin(w) / 2 * sqrt(2.0)
        let a0 = (a + 1) + (a - 1) * cw + sa
        return Coef(b0: a * ((a + 1) - (a - 1) * cw + sa) / a0, b1: 2 * a * ((a - 1) - (a + 1) * cw) / a0,
                    b2: a * ((a + 1) - (a - 1) * cw - sa) / a0, a1: -2 * ((a - 1) + (a + 1) * cw) / a0, a2: ((a + 1) + (a - 1) * cw - sa) / a0)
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
