import Foundation
import AVFoundation
import Accelerate

/// The automix's moves, moment by moment, as plain numbers: the live mix and the rendered one follow the same script.
struct MixScript: Sendable {
    enum Style: Sendable { case fade, blend, dj }
    /// The DJ cut's effect on the playing track's last bars: an echo, a beat repeat (a roll), a tape stop or a gate.
    enum Fx: String, Sendable { case echo, repeater, tapeStop, gate }
    /// On the playing track: the mix starts, the next track takes over, the mix ends; when the next track comes in.
    let start: Double, swap: Double, end: Double, inAt: Double
    /// Where the next track starts, and the playing track's beat.
    let nextStart: Double, beat: Double
    /// The next track's speed against this one's: it plays at this one's tempo through the mix.
    let rate: Float
    let style: Style
    /// The mids change over between these, on the playing track (a beat apart: a clean swap, for clashing keys).
    var midFrom: Double = 0, midTo: Double = 0
    /// The next track's level and this one's during the mix, dB, so that both sound as loud.
    var trimIn: Float = 0, trimOut: Float = 0
    var fx: Fx = .echo
    /// How this track's level falls in a crossfade: 1 equal power; under 1 held up (it fades on its own).
    var fadeShape: Float = 1
    /// How the mix is styled for the music. A blend: dance music with the filter build before the swap, rap with a
    /// short build and an echo thrown on the swap, pop with a light echo. A crossfade: plain, or filtered (this track
    /// thins out from the bottom while the next one's bass waits for the middle).
    enum Flavor: Sendable { case plain, filtered, dance, hiphop, pop }
    var flavor: Flavor = .plain
    /// The echo's delay: a beat or a part of it, kept within 0.25…0.6 s.
    var echoSec: Double = 0.5
    /// While both sing, this track's voice is turned down (its mids, −8 dB): between these, on the playing track.
    var duckFrom: Double = 0, duckTo: Double = 0

    /// Beat pins: bar by bar over the mix, how far the next track's hits really are off this one's, as a shift of the
    /// next track (its seconds) at a moment of this one. The tempo ratio and the one offset hold the beats together on
    /// the whole; the pins take up what is left, a tempo that wanders a little within a track. Between pins the shift
    /// changes evenly, never faster than 1 % of the speed; after the last one it holds. Empty: no pins.
    struct Pin: Sendable { let at: Double, shift: Double }
    var pins: [Pin] = []
    /// The next track's tempo goes back to its own between these, on this track's clock (seconds past `end` run on
    /// at its speed, 1): `relFrom` at or after the mix end, `relLen` 0 when the tempo was not changed.
    var relFrom: Double = 0, relLen: Double = 0
    /// Where the next track plays at its own tempo again.
    var releaseEnd: Double { relLen > 0 ? max(end, relFrom + relLen) : end }

    var length: Double { max(0.001, end - start) }

    /// What the pins add to the next track's speed at `pos` (its seconds per second of this one's): 0 outside them.
    func pinSlope(_ pos: Double) -> Double {
        guard pins.count >= 2, pos >= pins[0].at, pos < pins[pins.count - 1].at else { return 0 }
        var k = 0
        while k + 2 < pins.count && pins[k + 1].at <= pos { k += 1 }
        return (pins[k + 1].shift - pins[k].shift) / max(0.001, pins[k + 1].at - pins[k].at)
    }

    /// The tempo: (this track's speed, the next one's) at `pos`. This track keeps its own tempo all through. The next
    /// one plays at this one's tempo through the mix (`rate`), then, between `relFrom` and `relFrom + relLen`, eases
    /// back to its own: the speed follows an S-curve, so it neither starts nor ends with a jump.
    func speeds(_ pos: Double) -> (out: Float, inn: Float) {
        guard relLen > 0, pos > relFrom else { return (1, rate) }
        let x = Float(min(1, (pos - relFrom) / relLen))
        return (1, rate + (1 - rate) * x * x * (3 - 2 * x))
    }

    /// This track's voice while both sing: 1, or down to 0.4 (−8 dB) with half-second ramps.
    func duck(_ pos: Double) -> Float {
        guard duckTo > duckFrom else { return 1 }
        let x = min(1, max(0, min((pos - duckFrom) / 0.5, (duckTo - pos) / 0.5)))
        return 1 - 0.6 * Float(x)
    }

    struct Deck { var volume: Float = 1; var knobs = BassKnob.Knobs() }

    /// Asymmetric equal-power curves: what comes in rises late, what goes stays up long.
    private static func up(_ t: Double) -> Float { Float(pow(sin(min(1, max(0, t)) * .pi / 2), 1.3)) }
    private static func down(_ t: Double) -> Float { Float(pow(cos(min(1, max(0, t)) * .pi / 2), 0.8)) }

    /// Both decks' levels and DJ controls at `pos` on the playing track. Same as the Android app's mix.
    func levels(_ pos: Double) -> (out: Deck, inn: Deck) {
        var o = Deck(), i = Deck(volume: 0)
        i.knobs.trimDB = trimIn
        let k = min(1, max(0, (pos - start) / length))
        switch style {
        case .fade:
            o.volume = powf(Float(cos(k * .pi / 2)), fadeShape)
            i.volume = Float(sin(k * .pi / 2))
            if flavor == .filtered {
                // This track thins out from the bottom (30 → 240 Hz); the next one's bass comes in over the middle.
                o.knobs.highPassHz = Float(30 * pow(8, k))
                i.knobs.low = Self.up((k - 0.35) / 0.4)
            }
        case .blend:
            // An isolator blend over the whole overlap: the next track's highs come in first (and this one's go), then
            // the mids, and on the swap the basses change places; then what is left of this track fades.
            let hx = (pos - start) / (0.3 * length)
            let mx = (pos - midFrom) / max(0.001, midTo - midFrom)
            let swapped = pos >= swap
            i.knobs.high = Self.up(hx); o.knobs.high = Self.down(hx)
            i.knobs.mid = Self.up(mx); o.knobs.mid = Self.down(mx)
            i.knobs.low = swapped ? 1 : 0; o.knobs.low = swapped ? 0 : 1
            i.volume = pos >= inAt ? 1 : 0
            o.volume = swapped ? Float(cos(min(1, max(0, (pos - swap) / max(0.001, end - swap))) * .pi / 2)) : 1
            // This track is turned down over the first bars when the next one could not be turned up enough.
            o.knobs.trimDB = trimOut * Float(min(1, max(0, (pos - start) / (16 * beat))))
            // The build: over the 2 bars before the swap a filter takes this track's bass and body away, then thins it
            // further while it fades.
            // Rap builds over a bar only.
            let lead = flavor == .hiphop ? 4 * beat : 8 * beat
            let build = (pos - (swap - lead)) / lead
            let after = min(1, max(0, (pos - swap) / max(0.001, end - swap)))
            o.knobs.highPassHz = build <= 0 ? 0 : !swapped ? Float(40 * pow(10, build)) : Float(400 * pow(3, after))
            // On the swap an echo is thrown on what is left of this track (rap more, pop a little), dying with it.
            if swapped, flavor == .hiphop || flavor == .pop {
                o.knobs.echoSec = Float(echoSec); o.knobs.echoSend = Float((flavor == .hiphop ? 0.35 : 0.2) * (1 - after))
            }
        case .dj:
            // This track: the filter sweeps up over its last 4 bars and its effect takes the end; on the cut its sound
            // stops (an echo rings out as it fades). The next track comes in on the cut, whole.
            let f = min(1, max(0, (pos - start) / max(0.001, swap - start)))
            var e = beat; while e > 1.2 { e /= 2 }; while e < 0.3 { e *= 2 }
            o.knobs.echoSec = Float(e)
            let bar = 4 * beat
            let last = Float(min(1, max(0, (f - 0.75) / 0.25)))
            if pos < swap {
                switch fx {
                case .echo:
                    o.knobs.highPassHz = Float(40 * pow(30, f)); o.knobs.echoSend = 0.5 * last; o.knobs.dry = 1 - 0.2 * last
                case .repeater:
                    // A roll over the last bar: the last beat loops for two beats, then its second half (eighths) for
                    // the last two. It never goes faster: shorter slices stutter. A half under 0.18 s (over 166 BPM)
                    // stays a whole beat.
                    o.knobs.highPassHz = Float(40 * pow(15, f))
                    let q = Int(floor((pos - (swap - bar)) / beat + 1e-6))
                    if q >= 0 { o.knobs.repeatSec = Float(q >= 2 && beat / 2 >= 0.18 ? beat / 2 : beat) }
                    if q >= 3 { o.knobs.echoSend = 0.35 }
                case .tapeStop:
                    // The tape slows to a stop over the last two beats; the filter only thins it a little before.
                    o.knobs.highPassHz = Float(40 * pow(4, f))
                    o.knobs.tapeStop = Float(min(1, max(0, (pos - (swap - 2 * beat)) / (2 * beat))))
                case .gate:
                    // Over the last two bars a gate in eighths, then sixteenths, cuts deeper and deeper.
                    o.knobs.highPassHz = Float(40 * pow(20, f))
                    let g = (pos - (swap - 2 * bar)) / (2 * bar)
                    if g >= 0 { o.knobs.gateSec = Float(g < 0.5 ? beat / 2 : beat / 4); o.knobs.gateDepth = Float(0.5 + 0.5 * min(1, g * 1.5)) }
                }
            } else {
                o.knobs.highPassHz = 1200; o.knobs.echoSend = 0; o.knobs.dry = 0
            }
            // Before the cut's start the track plays untouched: the sweep would start at 40 Hz there already, and the
            // rendered piece would no longer match the track where the player joins it.
            if pos < start { o.knobs = BassKnob.Knobs() }
            i.volume = pos >= swap ? 1 : 0
            o.volume = pos < swap ? 1 : Float(cos(min(1, max(0, (pos - swap) / max(0.001, end - swap))) * .pi / 2))
        }
        if style != .dj { o.knobs.mid *= duck(pos) }
        return (o, i)
    }

    /// An echo's delay for a beat of `beat` s: the beat, halved or doubled into 0.25…0.6 s.
    static func echo(_ beat: Double) -> Double {
        guard beat > 0 else { return 0.5 }
        var e = beat; while e > 0.6 { e /= 2 }; while e < 0.25 { e *= 2 }
        return e
    }
}

/// The automix rendered ahead into one piece of sound. AVPlayer cannot glide its speed: every change of its rate
/// stops the sound for about a tenth of a second, so a live tempo glide stutters. Here both tracks go through
/// Apple's time-stretch offline, with the tempo gliding as smoothly as it likes, the DJ controls and the levels of
/// the script; the player then plays the piece in place of the two tracks. It starts on the playing track's sample
/// and ends on the next one's (both found by correlation), with a short crossfade at each end, so the joins are not heard.
enum MixRenderer {
    struct Result: Sendable {
        let url: URL
        /// Seconds of sound.
        let duration: Double
        /// The playing track's time at the first sample, and the next track's time at the last one.
        let entry: Double, exit: Double
        /// The crossfade at each end, seconds.
        let fade: Double
        /// The playing track's time and the next one's (−1 until it comes in), every `hop` seconds of the piece.
        let hop: Double
        let outPos: [Double], inPos: [Double]

        func outAt(_ t: Double) -> Double { Self.lookup(outPos, t / hop) }
        func inAt(_ t: Double) -> Double { Self.lookup(inPos, t / hop) }
        private static func lookup(_ a: [Double], _ x: Double) -> Double {
            guard !a.isEmpty else { return 0 }
            let i = min(a.count - 1, max(0, Int(x)))
            let j = min(a.count - 1, i + 1), f = min(1, max(0, x - Double(i)))
            if a[i] < 0 || a[j] < 0 { return a[j] }
            return a[i] + (a[j] - a[i]) * f
        }
    }

    static let rate = 44100.0

    /// Renders the mix from `entry` on the playing track (a moment before the script's start, at its own tempo)
    /// until the next track plays alone. Nil if anything fails: the player then mixes live, without the glide.
    nonisolated static func render(out outURL: URL, inn inURL: URL, script s: MixScript, entry: Double, to dest: URL) async -> Result? {
        let sr = rate, pad = 0.5, chunk = 512, fade = 0.12
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2) else { return nil }
        // How long the mix takes, in its own seconds: the playing track at its own speed to the mix end, then the next
        // one alone until its tempo is its own again. Past its decoded end the playing track's deck gives silence.
        let wall = s.releaseEnd + 0.8 - entry + pad + 2
        guard let outSrc = await decode(outURL, from: entry - pad, to: s.end + 1.5),
              let inSrc = await decode(inURL, from: s.nextStart, to: s.nextStart + wall * Double(max(1, s.rate)) + 2),
              outSrc.l.count > Int(sr), inSrc.l.count > Int(sr) else { return nil }
        guard let deckO = Deck(outSrc, fmt), let deckI = Deck(inSrc, fmt) else { return nil }
        let latency = max(0, deckO.tp.auAudioUnit.latency)

        let knobO = BassKnob(), knobI = BassKnob()
        let dspO = EQProcessor(bass: knobO), dspI = EQProcessor(bass: knobI)
        dspO.prepare(fmt.streamDescription.pointee); dspI.prepare(fmt.streamDescription.pointee)

        var mixL = [Float](), mixR = [Float]()
        mixL.reserveCapacity(Int(wall * sr)); mixR.reserveCapacity(Int(wall * sr))
        var outPos = [Double](), inPos = [Double]()
        var srcO = outSrc.start, srcI = inSrc.start
        var inOn = false
        var volO: Float = 1, volI: Float = 0, lastO: Float = 1
        let maxChunks = Int(wall * sr) / chunk + 1
        var n = 0
        while n < maxChunks {
            // What is heard now lags what goes in by the time-stretch's latency.
            let heardO = srcO - latency * Double(lastO)
            let (o, iBase) = s.speeds(heardO)
            // The next track's speed with the pins: its position runs `rate` plus the pins' slope per second of this one's.
            let i = iBase + o * Float(s.pinSlope(heardO))
            lastO = o
            guard deckO.render(chunk, rate: o) else { return nil }
            srcO += Double(o) * Double(chunk) / sr
            if !inOn, srcO >= s.inAt { inOn = true }
            var heardI = -1.0
            if inOn {
                guard deckI.render(chunk, rate: i) else { return nil }
                heardI = srcI - latency * Double(i)
                srcI += Double(i) * Double(chunk) / sr
            }
            let lv = s.levels(heardO)
            knobO.set(lv.out.knobs); knobI.set(lv.inn.knobs)
            dspO.process(deckO.buf.mutableAudioBufferList, chunk)
            if inOn { dspI.process(deckI.buf.mutableAudioBufferList, chunk) }
            // Levels glide across the chunk, so they never step.
            let o0 = volO, o1 = lv.out.volume, i0 = volI, i1 = inOn ? lv.inn.volume : 0
            volO = o1; volI = i1
            let ol = deckO.buf.floatChannelData![0], or = deckO.buf.floatChannelData![1]
            let il = deckI.buf.floatChannelData![0], ir = deckI.buf.floatChannelData![1]
            for f in 0..<chunk {
                let g = Float(f + 1) / Float(chunk)
                let go = o0 + (o1 - o0) * g, gi = i0 + (i1 - i0) * g
                mixL.append(ol[f] * go + (inOn ? il[f] * gi : 0))
                mixR.append(or[f] * go + (inOn ? ir[f] * gi : 0))
            }
            outPos.append(heardO); inPos.append(heardI)
            n += 1
            // Done once the next track has played alone at its own tempo a little while (for the join to be found on it).
            if heardO >= s.releaseEnd + 0.8 { break }
        }
        guard n < maxChunks else { return nil }
        let hop = Double(chunk) / sr

        // The join on the playing track: where in the piece its sample at `entry` is.
        let w = 8192
        let mono = zip(mixL, mixR).map { ($0 + $1) * 0.5 }
        let outMono = zip(outSrc.l, outSrc.r).map { ($0 + $1) * 0.5 }
        let ref0 = Int(((entry - outSrc.start) * sr).rounded())
        guard ref0 >= 0, ref0 + w <= outMono.count,
              let (n0, c0) = match(mono, Array(outMono[ref0..<(ref0 + w)]), from: ref0 - 1024, to: ref0 + 12000), c0 > 0.7 else {
            NSLog("YMUC render: no entry join"); return nil
        }
        // The join on the next track: which of its samples the piece ends on.
        let last = mono.count
        let f1 = last - w - 512
        let inMono = zip(inSrc.l, inSrc.r).map { ($0 + $1) * 0.5 }
        let estI = lookup(inPos, Double(f1) / Double(chunk))
        guard f1 > n0, estI >= 0 else { return nil }
        let e1 = Int(((estI - inSrc.start) * sr).rounded())
        let seg = Array(mono[f1..<(f1 + w)])
        guard let (m1, c1) = match(inMono, seg, from: e1 - 6615, to: e1 + 6615), c1 > 0.6 else {
            NSLog("YMUC render: no exit join"); return nil
        }
        let exit = inSrc.start + Double(m1) / sr + Double(last - f1) / sr

        // Trim to the joins, put the crossfades in, write it out.
        let count = last - n0
        guard count > Int(2 * sr), let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(count)) else { return nil }
        pcm.frameLength = AVAudioFrameCount(count)
        let fl = Int(fade * sr)
        let pl = pcm.floatChannelData![0], pr = pcm.floatChannelData![1]
        for k in 0..<count {
            var g: Float = 1
            if k < fl { g = Float(k) / Float(fl) } else if k >= count - fl { g = Float(count - 1 - k) / Float(fl) }
            pl[k] = mixL[n0 + k] * g; pr[k] = mixR[n0 + k] * g
        }
        try? FileManager.default.removeItem(at: dest)
        do {
            let file = try AVAudioFile(forWriting: dest, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: pcm)
        } catch { NSLog("YMUC render: write failed %@", "\(error)"); return nil }

        // The maps of both tracks' times, on the piece's own clock, put right by the joins.
        let skip = Double(n0) / Double(chunk)
        let dO = entry - lookup(outPos, skip)
        let dI = (exit - Double(last - f1) / sr) - estI
        var oMap = [Double](), iMap = [Double]()
        var t = 0.0
        while t * sr < Double(count) {
            let x = skip + t / hop
            oMap.append(lookup(outPos, x) + dO)
            let v = lookup(inPos, x)
            iMap.append(v < 0 ? -1 : v + dI)
            t += hop
        }
        NSLog("YMUC render: %.1f s, entry %.3f (corr %.2f), exit %.3f (corr %.2f), latency %.0f ms", Double(count) / sr, entry, c0, exit, c1, latency * 1000)
        return Result(url: dest, duration: Double(count) / sr, entry: entry, exit: exit, fade: fade, hop: hop, outPos: oMap, inPos: iMap)
    }

    private static func lookup(_ a: [Double], _ x: Double) -> Double {
        guard !a.isEmpty else { return -1 }
        let i = min(a.count - 1, max(0, Int(x))), j = min(a.count - 1, i + 1)
        if a[i] < 0 || a[j] < 0 { return a[j] }
        return a[i] + (a[j] - a[i]) * min(1, max(0, x - Double(i)))
    }

    /// Where in `hay` (starting between `from` and `to`) `needle` fits best, and how well (normalised correlation).
    private static func match(_ hay: [Float], _ needle: [Float], from: Int, to: Int) -> (Int, Float)? {
        let w = needle.count
        let lo = max(0, from), hi = min(hay.count - w, to)
        guard hi > lo else { return nil }
        var nn: Float = 0
        vDSP_svesq(needle, 1, &nn, vDSP_Length(w))
        guard nn > 1e-6 else { return nil }
        var best = lo, bestC: Float = -2
        hay.withUnsafeBufferPointer { h in
            needle.withUnsafeBufferPointer { nd in
                for k in lo...hi {
                    var dot: Float = 0, hh: Float = 0
                    vDSP_dotpr(h.baseAddress! + k, 1, nd.baseAddress!, 1, &dot, vDSP_Length(w))
                    vDSP_svesq(h.baseAddress! + k, 1, &hh, vDSP_Length(w))
                    let c = hh > 1e-9 ? dot / sqrt(hh * nn) : -1
                    if c > bestC { bestC = c; best = k }
                }
            }
        }
        return (best, bestC)
    }

    /// `from`…`to` seconds of a file as 44.1 kHz stereo, the channels apart, and the time of its first sample.
    private static func decode(_ url: URL, from: Double, to: Double) async -> (l: [Float], r: [Float], start: Double)? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(out)
        let a = max(0, from)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: a, preferredTimescale: 44100), end: CMTime(seconds: max(a + 1, to), preferredTimescale: 44100))
        guard reader.startReading() else { return nil }
        var l = [Float](), r = [Float]()
        l.reserveCapacity(Int((to - a) * rate)); r.reserveCapacity(Int((to - a) * rate))
        var start: Double?
        while let b = out.copyNextSampleBuffer() {
            if start == nil { let p = CMSampleBufferGetPresentationTimeStamp(b).seconds; start = p.isFinite ? p : a }
            guard let block = CMSampleBufferGetDataBuffer(b) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer) == noErr, let pointer else { continue }
            pointer.withMemoryRebound(to: Float.self, capacity: length / 4) { p in
                var i = 0
                while i + 1 < length / 4 { l.append(p[i]); r.append(p[i + 1]); i += 2 }
            }
        }
        guard let start, reader.status != .failed else { return nil }
        return (l, r, start)
    }

    /// One deck of the offline mix: the decoded piece, played through the time-stretch.
    private final class Deck {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let tp = AVAudioUnitTimePitch()
        let buf: AVAudioPCMBuffer

        init?(_ src: (l: [Float], r: [Float], start: Double), _ fmt: AVAudioFormat) {
            do {
                try engine.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: 4096)
                engine.attach(player); engine.attach(tp)
                engine.connect(player, to: tp, format: fmt)
                engine.connect(tp, to: engine.mainMixerNode, format: fmt)
                let n = src.l.count
                guard let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n)),
                      let out = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096) else { return nil }
                pcm.frameLength = AVAudioFrameCount(n)
                src.l.withUnsafeBufferPointer { pcm.floatChannelData![0].update(from: $0.baseAddress!, count: n) }
                src.r.withUnsafeBufferPointer { pcm.floatChannelData![1].update(from: $0.baseAddress!, count: n) }
                buf = out
                player.scheduleBuffer(pcm, at: nil)
                try engine.start()
                player.play()
            } catch { NSLog("YMUC render: engine %@", "\(error)"); return nil }
        }

        func render(_ frames: Int, rate: Float) -> Bool {
            if tp.rate != rate { tp.rate = rate }
            guard let st = try? engine.renderOffline(AVAudioFrameCount(frames), to: buf), st == .success else { return false }
            return Int(buf.frameLength) == frames
        }

        deinit { player.stop(); engine.stop() }
    }
}
