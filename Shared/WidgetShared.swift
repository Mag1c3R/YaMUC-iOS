import Foundation
import AppIntents

/// What the home screen widget shows: the app writes it to the shared app group, the widget reads it.
struct WidgetState: Codable, Equatable {
    var trackId: String?
    var title = "Моя волна"
    var artist = "YaMUC"
    var playing = false
    var liked = false
    var wave = false
}

enum WidgetShared {
    static let kind = "YaMUCPlayer"
    static let baseGroup = "group.io.github.mag1c3r.ymuc.ios"

    /// AltStore and SideStore rename app groups when they sign the app (they add the team id),
    /// so the real name comes from the provisioning profile inside the bundle.
    static let group: String = {
        guard let data = try? Data(contentsOf: Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")),
              let start = data.range(of: Data("<?xml".utf8)), let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
              let groups = (plist["Entitlements"] as? [String: Any])?["com.apple.security.application-groups"] as? [String], !groups.isEmpty
        else { return baseGroup }
        return groups.first { $0.hasPrefix(baseGroup) } ?? groups[0]
    }()

    static var container: URL? { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) }
    static var stateFile: URL? { container?.appendingPathComponent("widget.json") }
    static var coverFile: URL? { container?.appendingPathComponent("widget-cover.jpg") }

    static func read() -> WidgetState {
        guard let url = stateFile, let data = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(WidgetState.self, from: data) else { return WidgetState() }
        return s
    }

    static func write(_ s: WidgetState) {
        guard let url = stateFile, let data = try? JSONEncoder().encode(s) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

enum WidgetAction: String { case toggle, next, previous, like }

// Audio playback intents run in the app's process (the system starts it in the background when
// needed), so the widget's buttons drive the real player.

struct WidgetToggleIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Играть или пауза"
    func perform() async throws -> some IntentResult { await widgetPerform(.toggle); return .result() }
}

struct WidgetNextIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Следующий трек"
    func perform() async throws -> some IntentResult { await widgetPerform(.next); return .result() }
}

struct WidgetPreviousIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Предыдущий трек"
    func perform() async throws -> some IntentResult { await widgetPerform(.previous); return .result() }
}

struct WidgetLikeIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Нравится"
    func perform() async throws -> some IntentResult { await widgetPerform(.like); return .result() }
}

@MainActor private func widgetPerform(_ a: WidgetAction) {
    #if !WIDGET
    AppModel.shared.widgetAction(a)
    #endif
}
