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
    nonisolated static func audioMix(for item: AVPlayerItem) async -> AVAudioMix? {
        guard let track = try? await item.asset.loadTracks(withMediaType: .audio).first else { return nil }
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0, clientInfo: nil,
            init: { _, _, storage in storage.pointee = Unmanaged.passRetained(EQProcessor()).toOpaque() },
            finalize: { tap in Unmanaged<EQProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, format in
                Unmanaged<EQProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().prepare(format.pointee)
            },
            unprepare: nil,
            process: { tap, frames, _, buffers, framesOut, flagsOut in
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, nil, framesOut) == noErr else { return }
                Unmanaged<EQProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().process(buffers, Int(framesOut.pointee))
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

    func prepare(_ f: AudioStreamBasicDescription) {
        sampleRate = f.mSampleRate > 0 ? f.mSampleRate : 44100
        interleaved = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        isFloat = f.mFormatFlags & kAudioFormatFlagIsFloat != 0 && f.mBitsPerChannel == 32
        channels = max(1, Int(f.mChannelsPerFrame))
        states = Array(repeating: Array(repeating: State(), count: 5), count: channels)
        version = -1
    }

    func process(_ list: UnsafeMutablePointer<AudioBufferList>, _ frames: Int) {
        if let (enabled, gains, v) = EQParams.shared.tryRead(), v != version {
            version = v
            on = enabled && gains.contains { $0 != 0 }
            for i in 0..<5 { coefs[i] = Self.coef(band: i, db: Double(gains[i]), rate: sampleRate) }
        }
        guard on, isFloat, frames > 0 else { return }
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
