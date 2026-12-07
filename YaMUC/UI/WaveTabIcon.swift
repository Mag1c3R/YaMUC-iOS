import SwiftUI
import UIKit

/// The wave tab's icon. At rest it is the tab-wave asset; while the wave plays its five bars rise and fall,
/// each at its own pace, like the bars on the Wave tab. The frames are template images, so the system tab bar
/// tints them like any other tab icon.
struct WaveTabIcon: View {
    @Environment(AppModel.self) private var app
    @State private var clock = WaveIconClock()

    var body: some View {
        let playing = app.wave.active && app.player.playing
        Group {
            if let frame = clock.frame { Image(uiImage: frame) } else { Image("tab-wave") }
        }
        .task(id: playing) { await clock.run(playing: playing) }
    }
}

/// Draws the frames of [WaveTabIcon], about 20 a second. Starting and stopping ease in and out over a few
/// tenths of a second, so the bars never jump.
@MainActor @Observable
final class WaveIconClock {
    private(set) var frame: UIImage?
    @ObservationIgnored private var time = 0.0
    @ObservationIgnored private var motion = 0.0

    func run(playing: Bool) async {
        let step = 1.0 / 20
        while !Task.isCancelled {
            if playing { time += step }
            motion = playing ? min(1, motion + step * 3) : max(0, motion - step * 3)
            if motion == 0 { frame = nil; return }
            frame = Self.draw(time: time, motion: motion)
            try? await Task.sleep(for: .seconds(step))
        }
    }

    // Bar heights of tab-wave.svg in its 24-point box: the icon at rest.
    private static let rest: [Double] = [5, 12, 18.4, 10.4, 4]

    static func draw(time t: Double, motion m: Double) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { _ in
            UIColor.black.setFill()
            for i in 0..<5 {
                let live = 4 + 16 * abs(sin(t * (2.1 + Double(i) * 0.37) + Double(i) * 1.3))
                let h = rest[i] + (live - rest[i]) * m
                UIBezierPath(roundedRect: CGRect(x: 1.8 + Double(i) * 4.4, y: 12 - h / 2, width: 2.8, height: h), cornerRadius: 1.4).fill()
            }
        }.withRenderingMode(.alwaysTemplate)
    }
}
