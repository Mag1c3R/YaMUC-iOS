import Foundation
import WidgetKit

/// The home screen widget's side in the app: its buttons arrive here, and what plays goes out to it.
extension AppModel {
    /// One model for the whole process, so the widget's buttons reach the same player as the screen
    /// (also when the system starts the app in the background just for a button).
    static let shared = AppModel()

    private static var lastWidget: WidgetState?
    private static var coverFor: String?

    func widgetAction(_ a: WidgetAction) {
        switch a {
        case .toggle: if player.current == nil { wave.play() } else { player.toggle() }
        case .next: player.next()
        case .previous: player.previous()
        case .like: if let t = player.current, signedIn { setLiked(t, !likes.contains(t.id)) }
        }
        publishWidget()
    }

    /// Writes the widget's state when something it shows changed; with a new track, its cover too.
    func publishWidget() {
        guard WidgetShared.container != nil else { return }
        let t = player.current
        var s = WidgetState()
        if let t {
            s.trackId = t.id; s.title = t.fullTitle; s.artist = t.artistLine
            s.playing = player.playing; s.liked = likes.contains(t.id); s.wave = wave.active
        }
        guard s != Self.lastWidget else { return }
        let trackChanged = s.trackId != Self.lastWidget?.trackId
        Self.lastWidget = s
        WidgetShared.write(s)
        guard trackChanged else { return reloadWidget() }
        Self.coverFor = t?.id
        if let file = WidgetShared.coverFile { try? FileManager.default.removeItem(at: file) }
        guard let t, let url = coverURL(t.coverUri, 300) else { return reloadWidget() }
        reloadWidget()
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url), Self.coverFor == t.id, let file = WidgetShared.coverFile else { return }
            try? data.write(to: file, options: .atomic)
            reloadWidget()
        }
    }

    private func reloadWidget() { WidgetCenter.shared.reloadTimelines(ofKind: WidgetShared.kind) }
}
