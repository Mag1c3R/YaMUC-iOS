import SwiftUI
import WidgetKit
import AppIntents

private let accent = Color(red: 1, green: 0.839, blue: 0.039)

@main
struct YaMUCWidgets: WidgetBundle {
    var body: some Widget { PlayerWidget() }
}

/// The player on the home screen, as on Android: what plays, its cover and the buttons.
/// With nothing queued, play starts «Моя волна».
struct PlayerWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetShared.kind, provider: Provider()) { PlayerWidgetView(entry: $0) }
            .configurationDisplayName("YaMUC")
            .description("Что играет сейчас и кнопки плеера")
            .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct Entry: TimelineEntry {
    let date = Date()
    let state: WidgetState
    let cover: UIImage?
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(state: WidgetState(), cover: nil) }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) { completion(load()) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        completion(Timeline(entries: [load()], policy: .never))
    }

    private func load() -> Entry {
        let s = WidgetShared.read()
        let cover = s.trackId == nil ? nil : WidgetShared.coverFile.flatMap { UIImage(contentsOfFile: $0.path) }
        return Entry(state: s, cover: cover)
    }
}

struct PlayerWidgetView: View {
    let entry: Entry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .systemSmall: small
        default: medium
        }
    }

    private var state: WidgetState { entry.state }

    // MARK: 2×2: the cover fills it

    private var small: some View {
        VStack(alignment: .leading, spacing: 0) {
            label
            Spacer(minLength: 0)
            Text(state.title).font(.system(size: 15, weight: .bold)).lineLimit(1)
            Text(state.artist).font(.system(size: 12)).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
            HStack(spacing: 0) {
                control(WidgetPreviousIntent(), "backward.fill", 15)
                Spacer(minLength: 0)
                play(36)
                Spacer(minLength: 0)
                control(WidgetNextIntent(), "forward.fill", 15)
            }
            .padding(.top, 8)
        }
        .foregroundStyle(.white)
        .containerBackground(for: .widget) {
            ZStack {
                coverImage
                LinearGradient(colors: [.black.opacity(0.15), .black.opacity(0.35), .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
            }
        }
    }

    // MARK: 4×2: cover, title, like and the buttons over the blurred cover

    private var medium: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                coverImage
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    label
                    Text(state.title).font(.system(size: 16, weight: .bold)).lineLimit(1)
                    Text(state.artist).font(.system(size: 13)).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
                }
                Spacer(minLength: 0)
                if state.trackId != nil {
                    Button(intent: WidgetLikeIntent()) {
                        Image(systemName: state.liked ? "heart.fill" : "heart")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(state.liked ? accent : .white)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Нравится")
                }
            }
            HStack(spacing: 0) {
                Spacer()
                control(WidgetPreviousIntent(), "backward.fill", 20)
                Spacer()
                play(46)
                Spacer()
                control(WidgetNextIntent(), "forward.fill", 20)
                Spacer()
            }
        }
        .foregroundStyle(.white)
        .containerBackground(for: .widget) {
            ZStack {
                Color(white: 0.08)
                coverImage.blur(radius: 28).opacity(0.75)
                Color.black.opacity(0.35)
            }
        }
    }

    // MARK: Parts

    private var label: some View {
        HStack(spacing: 4) {
            Image(systemName: state.wave ? "dot.radiowaves.left.and.right" : "waveform")
            Text(state.wave ? "МОЯ ВОЛНА" : "YAMUC")
        }
        .font(.system(size: 10, weight: .bold))
        .tracking(0.8)
        .foregroundStyle(accent)
    }

    @ViewBuilder private var coverImage: some View {
        if let c = entry.cover {
            Image(uiImage: c).resizable().scaledToFill()
        } else {
            ZStack {
                LinearGradient(colors: [Color(white: 0.2), Color(white: 0.1)], startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "waveform").font(.system(size: 26, weight: .semibold)).foregroundStyle(accent.opacity(0.9))
            }
        }
    }

    private func play(_ size: CGFloat) -> some View {
        Button(intent: WidgetToggleIntent()) {
            Image(systemName: state.playing ? "pause.fill" : "play.fill")
                .font(.system(size: size * 0.42, weight: .bold))
                .foregroundStyle(.black)
                .frame(width: size, height: size)
                .background(accent, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(state.playing ? "Пауза" : "Играть")
    }

    private func control(_ intent: some AppIntent, _ icon: String, _ size: CGFloat) -> some View {
        Button(intent: intent) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .bold))
                .frame(width: size * 2.2, height: size * 2.2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
