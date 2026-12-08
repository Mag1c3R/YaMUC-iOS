import Foundation
import AVFoundation
import Accelerate
import SoundAnalysis

/// What the automix listens for besides the beat: which notes sound, so that clashing keys don't play over each
/// other for long, and where a voice sings or raps, so that two voices don't either.
enum Listen {
    /// The notes heard each second: 12 values a second, the loudness of each pitch class (C first), from the
    /// spectrum between 80 Hz and 2 kHz, on the piece's own tuning (it may be off A = 440 Hz by some cents).
    nonisolated static func chroma(_ x: [Float], rate: Double) -> [Float] {
        let log2n: vDSP_Length = 13, n = 1 << 13, hop = 2048
        guard x.count > n, let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }
        let binHz = rate / Double(n)
        let lo = Int((80 / binHz).rounded(.up)), hi = Int(2000 / binHz)
        let bins = hi - lo + 1
        let semis = (lo...hi).map { 12 * log2(Double($0) * binHz / 440) }
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        let frames = (x.count - n) / hop + 1
        var mags = [Float](repeating: 0, count: frames * bins)
        var buf = [Float](repeating: 0, count: n)
        var re = [Float](repeating: 0, count: n / 2), im = [Float](repeating: 0, count: n / 2)
        x.withUnsafeBufferPointer { xp in
            re.withUnsafeMutableBufferPointer { rp in
                im.withUnsafeMutableBufferPointer { ip in
                    var z = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    for f in 0..<frames {
                        vDSP_vmul(xp.baseAddress! + f * hop, 1, window, 1, &buf, 1, vDSP_Length(n))
                        buf.withUnsafeBufferPointer { bp in
                            bp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &z, 1, vDSP_Length(n / 2)) }
                        }
                        vDSP_fft_zrip(setup, &z, 1, log2n, FFTDirection(FFT_FORWARD))
                        for b in 0..<bins { let k = lo + b; mags[f * bins + b] = (rp[k] * rp[k] + ip[k] * ip[k]).squareRoot() }
                    }
                }
            }
        }
        // The tuning: where the spectrum's peaks sit against the equal-tempered grid, weighted by their loudness.
        var total = [Float](repeating: 0, count: bins)
        for f in 0..<frames { for b in 0..<bins { total[b] += mags[f * bins + b] } }
        var c = 0.0, s = 0.0
        for b in 1..<(bins - 1) where total[b] > total[b - 1] && total[b] > total[b + 1] {
            let d = semis[b] - semis[b].rounded()
            c += Double(total[b]) * cos(2 * .pi * d); s += Double(total[b]) * sin(2 * .pi * d)
        }
        let shift = atan2(s, c) / (2 * .pi)
        let pc = semis.map { (Int(($0 - shift).rounded()) + 9 + 1200) % 12 }
        let seconds = Int(Double(x.count) / rate)
        var out = [Float](repeating: 0, count: seconds * 12)
        for f in 0..<frames {
            let sec = Int((Double(f * hop) + Double(n) / 2) / rate)
            guard sec < seconds else { break }
            for b in 0..<bins { out[sec * 12 + pc[b]] += mags[f * bins + b] }
        }
        return out
    }

    /// How sure the system's sound classifier is, each second, that a voice sings, raps or speaks (0…1). Nil when it
    /// could not listen (too short, no classifier, or it gave nothing): then nothing is known about the voice, which
    /// is not the same as no voice.
    nonisolated static func voice(_ x: [Float], rate: Double) -> [Float]? {
        let seconds = Int(Double(x.count) / rate)
        guard seconds > 3, let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return nil }
        request.windowDuration = CMTime(seconds: 3, preferredTimescale: 1000)
        request.overlapFactor = 0.5
        let analyzer = SNAudioStreamAnalyzer(format: format)
        let heard = Heard()
        guard (try? analyzer.add(request, withObserver: heard)) != nil else { return nil }
        var pos = 0
        while pos < x.count {
            let k = min(Int(rate), x.count - pos)
            guard let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(k)) else { break }
            b.frameLength = AVAudioFrameCount(k)
            x.withUnsafeBufferPointer { _ = memcpy(b.floatChannelData![0], $0.baseAddress! + pos, k * 4) }
            analyzer.analyze(b, atAudioFramePosition: AVAudioFramePosition(pos))
            pos += k
        }
        analyzer.completeAnalysis()
        guard !heard.windows.isEmpty else { return nil }
        // Each second gets the mean of the windows around its middle.
        var sum = [Float](repeating: 0, count: seconds), count = sum
        for w in heard.windows {
            let first = max(0, Int((w.start - 0.5).rounded(.up))), last = min(seconds - 1, Int((w.start + w.length - 0.5).rounded(.down)))
            guard first <= last else { continue }
            for s in first...last { sum[s] += w.voice; count[s] += 1 }
        }
        return zip(sum, count).map { $1 > 0 ? $0 / $1 : 0 }
    }

    private final class Heard: NSObject, SNResultsObserving, @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [(start: Double, length: Double, voice: Float)] = []
        var windows: [(start: Double, length: Double, voice: Float)] { lock.withLock { rows } }
        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let r = result as? SNClassificationResult else { return }
            let v = ["singing", "rapping", "speech"].map { r.classification(forIdentifier: $0)?.confidence ?? 0 }.max() ?? 0
            lock.withLock { rows.append((r.timeRange.start.seconds, r.timeRange.duration.seconds, Float(v))) }
        }
    }

    /// How alike two stretches' notes are: the correlation of their pitch-class profiles, −1…1. Nil when either is
    /// mostly noise or drums (its profile flat), which clashes with nothing.
    nonisolated static func harmony(_ a: [Float], _ b: [Float]) -> Double? {
        guard a.count == 12, b.count == 12, clear(a), clear(b) else { return nil }
        return correlation(a.map(Double.init), b.map(Double.init))
    }

    /// Notes clear enough to judge a key by: a strong spread, and a profile that looks like a key (rap over a drum
    /// loop, or noise, has a weak, shapeless profile and is not judged). Same as the Android app's.
    nonisolated static func clear(_ c: [Float]) -> Bool {
        let m = c.reduce(0, +) / 12
        guard m > 0 else { return false }
        let sd = (c.reduce(0) { $0 + ($1 - m) * ($1 - m) } / 12).squareRoot()
        guard sd / m >= 0.3 else { return false }
        let x = c.map(Double.init)
        var best = -2.0
        for t in 0..<12 { for prof in [major, minor] { best = max(best, correlation(x, (0..<12).map { prof[($0 - t + 12) % 12] })) } }
        return best >= 0.6
    }

    /// The profile has notes in it: its spread is a fifth of its mean or more.
    nonisolated static func tonal(_ c: [Float]) -> Bool {
        let m = c.reduce(0, +) / 12
        guard m > 0 else { return false }
        let sd = (c.reduce(0) { $0 + ($1 - m) * ($1 - m) } / 12).squareRoot()
        return sd / m >= 0.2
    }

    private nonisolated static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        let ma = a.reduce(0, +) / Double(a.count), mb = b.reduce(0, +) / Double(b.count)
        var ab = 0.0, aa = 0.0, bb = 0.0
        for i in a.indices { let x = a[i] - ma, y = b[i] - mb; ab += x * y; aa += x * x; bb += y * y }
        return aa > 0 && bb > 0 ? ab / (aa * bb).squareRoot() : 0
    }

    private nonisolated static let major: [Double] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    private nonisolated static let minor: [Double] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

    /// The key the notes suggest (Krumhansl–Kessler profiles), with its Camelot code, as «Am 8A»; for the log.
    nonisolated static func key(_ c: [Float]) -> String {
        guard c.count == 12, tonal(c) else { return "?" }
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let camMajor = [8, 3, 10, 5, 12, 7, 2, 9, 4, 11, 6, 1], camMinor = [5, 12, 7, 2, 9, 4, 11, 6, 1, 8, 3, 10]
        let x = c.map(Double.init)
        var best = (score: -2.0, tonic: 0, minor: false)
        for (isMinor, profile) in [(false, major), (true, minor)] {
            for k in 0..<12 {
                let r = correlation(x, (0..<12).map { profile[($0 - k + 12) % 12] })
                if r > best.score { best = (r, k, isMinor) }
            }
        }
        return best.minor ? "\(names[best.tonic])m \(camMinor[best.tonic])A" : "\(names[best.tonic]) \(camMajor[best.tonic])B"
    }
}
