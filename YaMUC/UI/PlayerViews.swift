import SwiftUI

/// Where a view is in the window, asked for when needed. SwiftUI's global space is not the window's for the
/// mini player on the system tab bar: the bar hosts it apart, so its «global» frame starts at the top of the
/// screen and the full player grew out of there. UIKit's own conversion is the window's for both.
final class FrameProbe {
    fileprivate weak var view: UIView?
    var rect: CGRect {
        guard let v = view, v.window != nil else { return .zero }
        return v.convert(v.bounds, to: nil)
    }
}

struct FrameProbeView: UIViewRepresentable {
    let probe: FrameProbe
    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        probe.view = v
        return v
    }
    func updateUIView(_ v: UIView, context: Context) { probe.view = v }
}

/// The mini player on the system tab bar (iOS 26.1 and later), as in Apple Music: above the tabs, or between
/// the current tab and search when scrolling down has folded the bar. The bar gives it its glass.
@available(iOS 26.1, *)
struct AccessoryPlayer: View {
    @Environment(AppModel.self) private var app
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    var hidden = false
    var frame: FrameProbe? = nil
    var coverFrame: FrameProbe? = nil
    let onOpen: () -> Void
    var body: some View {
        if let t = app.player.current {
            MiniRow(track: t, style: placement == .inline ? .inline : .bar, coverProbe: coverFrame)
                .contentShape(Rectangle())
                .onTapGesture(perform: onOpen)
                .gesture(DragGesture(minimumDistance: 20).onEnded { v in if v.translation.height < -30 { onOpen() } })
                .background { if let frame { FrameProbeView(probe: frame) } }
                .opacity(hidden ? 0 : 1)
                .allowsHitTesting(!hidden)
        }
    }
}

struct MiniPlayer: View {
    @Environment(AppModel.self) private var app
    /// The full player's card is on screen and stands in for this one.
    var hidden = false
    var frame: FrameProbe? = nil
    var coverFrame: FrameProbe? = nil
    let onOpen: () -> Void
    var body: some View {
        if let t = app.player.current {
            MiniRow(track: t, coverProbe: coverFrame)
                .glassSurface(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .onTapGesture(perform: onOpen)
                .gesture(DragGesture(minimumDistance: 20).onEnded { v in if v.translation.height < -30 { onOpen() } })
                .background { if let frame { FrameProbeView(probe: frame) } }
                .opacity(hidden ? 0 : 1)
                .allowsHitTesting(!hidden)
        }
    }
}

/// What the mini player shows; the full player's card shows it too as it shrinks into the mini player.
struct MiniRow: View {
    @Environment(AppModel.self) private var app
    let track: Track
    var showCover = true
    /// card: our own floating glass; bar: on the system tab bar; inline: in the folded bar, between the tab and search.
    enum Style { case card, bar, inline }
    var style = Style.card
    var coverProbe: FrameProbe? = nil
    var body: some View {
        let t = track
        let card = style == .card
        HStack(spacing: style == .inline ? 8 : 10) {
            CoverView(uri: t.coverUri, size: card ? 42 : style == .bar ? 32 : 28, radius: card ? 14 : 7)
                .background { if let coverProbe { FrameProbeView(probe: coverProbe) } }
                .opacity(showCover ? 1 : 0)
            VStack(alignment: .leading, spacing: 2) {
                Text(t.fullTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                HStack(spacing: 4) {
                    if t.inBase { Badge(text: "UNC", filled: true) }
                    Text(t.artistLine).font(.caption).foregroundStyle(Color(white: 0.82)).lineLimit(1)
                }
            }
            .id(t.id)
            .transition(.asymmetric(insertion: .move(edge: app.player.direction > 0 ? .trailing : .leading).combined(with: .opacity), removal: .opacity))
            Spacer(minLength: 4)
            Button { Haptics.play(); app.player.toggle() } label: {
                Image(systemName: app.player.playing ? "pause.fill" : "play.fill").font(card ? .title2 : .title3).frame(width: card ? 40 : 34, height: 40)
            }
            // The folded bar has room for play only, as in Apple Music.
            if style != .inline {
                Button { Haptics.tap(); app.player.next() } label: { Image(systemName: "forward.fill").font(card ? .title3 : .body).frame(width: card ? 36 : 32, height: 40) }
                    .disabled(!app.player.hasNext)
            }
        }
        .foregroundStyle(.white)
        // On the bar the cover keeps the same margin from the capsule's edge as from its top and bottom.
        .padding(.leading, card ? 8 : style == .bar ? 14 : 12).padding(.trailing, card ? 6 : 10).padding(.vertical, card ? 7 : 0)
        .overlay(alignment: .bottom) {
            if card {
                GeometryReader { g in
                    Theme.accent.frame(width: g.size.width * (app.player.duration > 0 ? min(1, app.player.position / app.player.duration) : 0), height: 2)
                }
                .frame(height: 2)
                .padding(.horizontal, 18)
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: t.id)
    }
}

/// The full player as a card over everything, as in Apple Music: it grows out of the mini player,
/// follows the finger down (showing what is behind it) and shrinks back into the mini player, its cover
/// flying to the mini player's cover.
struct PlayerLayer: View {
    @Environment(AppModel.self) private var app
    let open: Bool
    @Binding var drag: CGFloat
    let mini: CGRect
    let miniCover: CGRect
    let hero: Bool
    @Binding var coverFrame: CGRect?
    let onClose: () -> Void
    let onNavigate: (Route) -> Void

    var body: some View {
        // The card covers the whole screen, so the safe area is handed to the full player by hand.
        GeometryReader { outer in
            card(insets: outer.safeAreaInsets)
        }
    }

    private func card(insets: EdgeInsets) -> some View {
        GeometryReader { g in
            let full = CGRect(origin: .zero, size: g.size)
            let start = mini.isEmpty ? CGRect(x: 16, y: g.size.height - 140, width: g.size.width - 32, height: 56) : mini
            let card = open ? full.offsetBy(dx: 0, dy: drag) : start
            let shape = RoundedRectangle(cornerRadius: open ? 44 : start.height < 52 ? start.height / 2 : 22, style: .continuous)
            let style: MiniRow.Style = start.height < 52 ? (start.width < 260 ? .inline : .bar) : .card
            // Where the cover lands. The probe has no frame while the bar is between hosts (just after coming back
            // to the app, or while it folds), and the cover then flew to the top corner: it lands where the mini
            // row puts its cover instead.
            let land = Self.landing(miniCover, in: start, style: style)
            ZStack(alignment: .topLeading) {
                Color.black.opacity(open ? 0.5 * max(0, 1 - drag / 600) : 0)
                Color.clear
                    .frame(width: card.width, height: card.height)
                    .glass(shape)
                    // On the system bar the bar draws its own capsule: ours fades in the last part of the landing,
                    // else the two outlines showed for a moment as a double line.
                    .modifier(LandingFade(open: open ? 1 : 0, fades: style != .card))
                    .overlay(shape.fill(Theme.background).opacity(open ? 1 : 0))
                    .offset(x: card.minX, y: card.minY)
                ZStack(alignment: .topLeading) {
                    FullPlayer(close: onClose, onNavigate: onNavigate, coverFrame: $coverFrame, hideCover: hero, drag: $drag, insets: insets)
                        .frame(width: full.width, height: full.height)
                        // Where the cover is, without the card's movement: the flying cover adds that itself.
                        .coordinateSpace(.named("fullPlayer"))
                        .offset(x: card.minX, y: card.minY)
                        .opacity(open ? 1 : 0)
                    if let t = app.player.current {
                        // On the system tab bar the mini player is a thin capsule (narrower when the bar is folded).
                        MiniRow(track: t, showCover: !hero, style: style)
                            .frame(width: start.width, height: start.height)
                            .offset(x: card.minX, y: card.minY)
                            .opacity(open ? 0 : 1)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: full.width, height: full.height, alignment: .topLeading)
                .mask(alignment: .topLeading) { shape.frame(width: card.width, height: card.height).offset(x: card.minX, y: card.minY) }
                if hero, let t = app.player.current, let c = coverFrame {
                    let r = open ? c.offsetBy(dx: 0, dy: drag) : land
                    CoverView(uri: t.coverUri, size: 360, radius: 0)
                        .scaleEffect(r.width / 360)
                        .frame(width: r.width, height: r.height)
                        // The mini player's own corner when landing (7 on the thin bar, 14 on the card), else a 28pt
                        // cover with a 14pt corner reads as a circle until the mini player's cover takes over.
                        .clipShape(RoundedRectangle(cornerRadius: open ? 14 : (land.width >= 40 ? 14 : 7), style: .continuous))
                        .shadow(color: .black.opacity(open ? 0.6 : 0), radius: 24, y: 12)
                        .offset(x: r.minX, y: r.minY)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: full.width, height: full.height, alignment: .topLeading)
        }
        .ignoresSafeArea()
        .allowsHitTesting(open)
    }

    /// The mini row's cover in the window: the probe's when it is inside the mini player, else where MiniRow lays it out.
    static func landing(_ probe: CGRect, in start: CGRect, style: MiniRow.Style) -> CGRect {
        if !probe.isEmpty, start.insetBy(dx: -8, dy: -8).contains(CGPoint(x: probe.midX, y: probe.midY)) { return probe }
        let (side, lead): (CGFloat, CGFloat) = switch style { case .card: (42, 8); case .bar: (32, 14); case .inline: (28, 12) }
        return CGRect(x: start.minX + lead, y: start.midY - side / 2, width: side, height: side)
    }
}

/// Keeps the card's glass whole while it shrinks and fades it only in the last fifth of the way into the bar.
private struct LandingFade: ViewModifier, Animatable {
    var open: Double
    let fades: Bool
    var animatableData: Double { get { open } set { open = newValue } }
    func body(content: Content) -> some View {
        content.opacity(fades ? min(1, max(0, open) * 5) : 1)
    }
}

enum PlayerPane { case cover, lyrics, queue }

struct FullPlayer: View {
    @Environment(AppModel.self) private var app
    let close: () -> Void
    let onNavigate: (Route) -> Void
    @Binding var coverFrame: CGRect?
    /// The flying cover of the open/close animation is drawn over this one.
    var hideCover = false
    var drag: Binding<CGFloat>? = nil
    var insets = EdgeInsets()
    @State private var pane: PlayerPane = .cover
    @State private var scrubbing: Double?
    @State private var vertical: Bool?

    var body: some View {
        let p: Player = app.player
        // A crossfade is shown like any change of track: only an automix has its own picture.
        let mix = p.mix?.kind == .automix ? p.mix : nil
        let mixing = mix?.phase == .mixing
        // From the swap on, the screen shows the next track: its cover, title and place in it.
        let nextShown = mixing && mix?.swapped == true ? mix : nil
        // «Далее» shows up only for an automix, 20 seconds before it starts, and goes away once the mix is over.
        let upNext = mix.flatMap { m in
            m.kind == .automix && (m.phase == .mixing || (m.phase == .ready && m.start - p.position <= 20)) ? m : nil
        }
        if let playingTrack = p.current {
            let t = nextShown?.next ?? playingTrack
            let position = nextShown?.nextPosition ?? p.position
            let duration = nextShown.map { $0.nextDuration > 0 ? $0.nextDuration : Double($0.next.durationMs) / 1000 } ?? p.duration
            VStack(spacing: 0) {
                HStack {
                    Button { Haptics.tap(); close() } label: { Image(systemName: "chevron.down").font(.title3.weight(.semibold)).frame(width: 44, height: 44) }
                    Spacer()
                    Capsule().fill(Color(white: 0.4)).frame(width: 36, height: 5)
                    Spacer()
                    Menu { TrackMenu(track: t).environment(\.navigate) { r in close(); onNavigate(r) } } label: {
                        Image(systemName: "ellipsis").font(.title3).frame(width: 44, height: 44)
                    }
                    .simultaneousGesture(TapGesture().onEnded { Haptics.tap() })
                }
                .padding(.horizontal, 8)

                ZStack {
                    switch pane {
                    case .cover:
                        DissolvingCover(id: t.id, uri: t.coverUri, size: min(UIScreen.main.bounds.width - 48, 360), slow: mixing)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("fullPlayer")) } action: { coverFrame = $0 }
                        .opacity(hideCover ? 0 : 1)
                        // On pause the cover steps back the way Apple Music's does: quickly, without a bounce, its
                        // shadow lifting; on play it springs out again past its size and settles.
                        .shadow(color: .black.opacity(p.playing ? 0.6 : 0.35), radius: p.playing ? 24 : 12, y: p.playing ? 12 : 6)
                        .scaleEffect(p.playing ? 1 : 0.76)
                        .animation(p.playing ? .spring(response: 0.5, dampingFraction: 0.58) : .spring(response: 0.32, dampingFraction: 0.92), value: p.playing)
                        .beatPulse(0.01)
                    case .lyrics: LyricsView(track: t).padding(.horizontal, 20)
                    case .queue: QueueView()
                    }
                }
                // The covers next to this one are fetched beforehand, so that a skip or a mix shows them at once.
                .task(id: upNext?.next.id) { if let u = coverURL(upNext?.next.coverUri, 600) { _ = await ImageMemory.load(u) } }
                .task(id: p.index) {
                    for i in [p.index + 1, p.index - 1] where p.queue.indices.contains(i) {
                        if let u = coverURL(p.queue[i].coverUri, 600) { _ = await ImageMemory.load(u) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(nextShown != nil ? .easeInOut(duration: 0.9) : .spring(response: 0.4, dampingFraction: 0.85), value: t.id)

                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(t.fullTitle).font(.title3.bold()).lineLimit(1)
                        HStack(spacing: 4) {
                            if t.inBase { Badge(text: "UNC", filled: true) }
                            if let a = t.artists.first(where: { isID($0.id) }) {
                                Button(t.artistLine) { Haptics.tap(); close(); onNavigate(.artist(a.id)) }.foregroundStyle(Theme.muted).lineLimit(1)
                            } else { Text(t.artistLine).foregroundStyle(Theme.muted).lineLimit(1) }
                        }
                    }
                    Spacer()
                    if app.account != nil {
                        let liked = app.likes.contains(t.id)
                        Button { Haptics.tap(); app.setLiked(t, !liked) } label: {
                            Image(systemName: liked ? "heart.fill" : "heart").font(.title2).foregroundStyle(liked ? Theme.accent : .white)
                                .symbolEffect(.bounce, value: liked)
                        }
                    }
                }
                .padding(.horizontal, 24).padding(.top, 12)
                .id(t.id)
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.6), value: t.id)

                VStack(spacing: 2) {
                    // While the tracks are being mixed the transition's name shows under the bar, between the times.
                    let badge: String? = {
                        guard let m = mix, m.phase == .mixing else { return nil }
                        return m.kind == .automix ? "Автомикс" : "Кроссфейд"
                    }()
                    SeekBar(value: duration > 0 ? (scrubbing ?? position) / duration : 0, badge: badge,
                            elapsed: formatDuration(Int64((scrubbing ?? position) * 1000)), total: formatDuration(Int64(duration * 1000))) { f in
                        scrubbing = f * duration
                    } onDone: {
                        // During a mix a seek calls it off: in the track the screen shows (the next one after the swap).
                        if let s = scrubbing { if nextShown != nil { p.seekNext(s) } else { p.seek(s) } }
                        scrubbing = nil
                    }
                }
                .padding(.horizontal, 24).padding(.top, 8)

                HStack {
                    Button { Haptics.tap(); p.toggleShuffle() } label: { Image(systemName: "shuffle").foregroundStyle(p.shuffle ? Theme.accent : Theme.muted) }
                    Spacer()
                    Button { Haptics.tap(); p.previous() } label: { Image(systemName: "backward.fill").font(.title) }
                    Spacer()
                    Button { Haptics.play(); p.toggle() } label: {
                        ZStack {
                            // The button pulses a little on each beat, together with the cover.
                            ZStack {
                                Circle().fill(Theme.accent).frame(width: 72, height: 72)
                                if p.buffering && !p.playing { ProgressView().tint(.black) }
                                else { Image(systemName: p.playing ? "pause.fill" : "play.fill").font(.system(size: 30)).foregroundStyle(.black).contentTransition(.symbolEffect(.replace)) }
                            }
                            .beatPulse(0.03)
                        }
                    }
                    .buttonStyle(PressStyle(scale: 0.9))
                    Spacer()
                    Button { Haptics.tap(); p.next() } label: { Image(systemName: "forward.fill").font(.title) }.disabled(!p.hasNext)
                    Spacer()
                    Button { Haptics.tap(); p.cycleRepeat() } label: {
                        Image(systemName: p.repeatMode == .one ? "repeat.1" : "repeat").foregroundStyle(p.repeatMode == .off ? Theme.muted : Theme.accent)
                    }
                }
                .font(.title3).foregroundStyle(.white)
                .padding(.horizontal, 32).padding(.vertical, 14)

                // The buttons sit at the bottom; when «Далее» comes up under them it lifts them, and they drop back
                // after the mix. The space is kept for it, so nothing above moves.
                let pills = HStack(spacing: 10) {
                    Pill(icon: "quote.bubble", label: "Текст", active: pane == .lyrics) { withAnimation(.spring(response: 0.4)) { pane = pane == .lyrics ? .cover : .lyrics } }
                    Pill(icon: "list.bullet", label: "Очередь", active: pane == .queue) { withAnimation(.spring(response: 0.4)) { pane = pane == .queue ? .cover : .queue } }
                    DownloadPill(track: t)
                }
                .padding(.horizontal, 20).padding(.bottom, 6)
                ZStack(alignment: .bottom) {
                    VStack(spacing: 0) { pills.hidden(); Color.clear.frame(height: 66) }.allowsHitTesting(false)
                    VStack(spacing: 0) {
                        pills
                        if let upNext {
                            UpNextCard(mix: upNext, position: p.position) { withAnimation(.spring(response: 0.4)) { pane = .queue } }
                                .padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 6)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                }
            }
            .padding(.top, insets.top).padding(.bottom, insets.bottom)
            .animation(.spring(response: 0.5, dampingFraction: 0.85), value: upNext == nil)
            .foregroundStyle(.white)
            .background {
                ZStack {
                    Theme.background
                    // The whole screen takes the cover's colours, and goes over to the next cover's smoothly.
                    CoverBackdrop(uri: t.coverUri, slow: nextShown != nil).allowsHitTesting(false)
                    LinearGradient(colors: [.clear, Theme.background.opacity(0.6)], startPoint: .top, endPoint: .bottom)
                }
                .ignoresSafeArea()
            }
            .onChange(of: pane) { _, p in if p != .cover { coverFrame = nil } }
            // Pull down: the card follows the finger; let go far or fast enough and it shrinks into the mini player.
            .gesture(DragGesture(minimumDistance: 12, coordinateSpace: .global)
                .onChanged { v in
                    if vertical == nil { vertical = v.translation.height > abs(v.translation.width) }
                    guard vertical == true, let drag else { return }
                    let y = max(0, v.translation.height)
                    drag.wrappedValue = y
                }
                .onEnded { v in
                    defer { vertical = nil }
                    guard vertical == true, let drag else { return }
                    let fling = v.predictedEndTranslation.height - v.translation.height
                    if v.translation.height > 140 || (v.translation.height > 40 && fling > 220) { close() }
                    else { withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) { drag.wrappedValue = 0 } }
                })
        } else {
            Color.clear.onAppear { close() }
        }
    }
}

/// One of the three big buttons under the player: an icon over a label, the three share the width.
private struct Pill<Icon: View>: View {
    let label: String
    let active: Bool
    var disabled = false
    let onTap: () -> Void
    @ViewBuilder let icon: () -> Icon

    var body: some View {
        // Just the icon, as asked: no caption, no plate. Turned on, it is yellow.
        Button { Haptics.tap(); onTap() } label: {
            icon().font(.system(size: 22, weight: .semibold)).frame(height: 26)
                .frame(maxWidth: .infinity).frame(height: 44)
                .foregroundStyle(active ? Theme.accent : .white)
                .contentShape(Rectangle())
                .opacity(disabled ? 0.4 : 1)
        }
        .buttonStyle(PressStyle(scale: 0.88))
        .disabled(disabled)
        .accessibilityLabel(label)
    }
}

extension Pill where Icon == Image {
    init(icon: String, label: String, active: Bool, onTap: @escaping () -> Void) {
        self.init(label: label, active: active, onTap: onTap) { Image(systemName: icon) }
    }
}

/// «Скачать» in the player: the progress while it downloads, «Скачано» after (tap to remove, with a question).
private struct DownloadPill: View {
    @Environment(AppModel.self) private var app
    let track: Track
    @State private var askRemove = false

    var body: some View {
        let store = app.store
        let done = store.isDownloaded(track.id)
        let state = store.states[track.id]
        Group {
            switch state {
            case .running(let p):
                Pill(label: "\(Int(p * 100))%", active: false, onTap: {}) {
                    ZStack {
                        Circle().stroke(Color.white.opacity(0.2), lineWidth: 2.5)
                        Circle().trim(from: 0, to: max(0.04, p)).stroke(Theme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round)).rotationEffect(.degrees(-90))
                    }
                    .frame(width: 20, height: 20).animation(.linear(duration: 0.2), value: p)
                }
            case .failed:
                Pill(label: "Повторить", active: false, onTap: { store.clearFailed(track.id); store.download(track) }) {
                    Image(systemName: "exclamationmark.arrow.circlepath").foregroundStyle(.red)
                }
            case nil:
                Pill(icon: done ? "checkmark.circle.fill" : "arrow.down.circle", label: done ? "Скачано" : "Скачать", active: done) {
                    if done { askRemove = true } else { store.download(track) }
                }
                .disabled(!done && !track.playable)
                .opacity(!done && !track.playable ? 0.4 : 1)
            }
        }
        .confirmationDialog("Удалить «\(track.fullTitle)» из скачанных?", isPresented: $askRemove, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) { Haptics.tap(); store.remove(track.id) }
        }
    }
}

// MARK: Lyrics
struct LyricsView: View {
    @Environment(AppModel.self) private var app
    let track: Track
    var body: some View {
        Loader("\(track.id):\(track.inBase)", load: { try await app.lyrics.get(track) }) { l in
            if let l, !l.lines.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if l.synced { SyncedLyrics(lyrics: l) } else { PlainLyrics(lyrics: l) }
                    if l.uncensored { Badge(text: "БЕЗ ЦЕНЗУРЫ", filled: true) }
                }
            } else {
                MessageView(icon: "quote.bubble", text: "У этого трека нет текста")
            }
        }
    }
}

/// The sung line is bright and large and sits in the middle; tap a line to jump there.
private struct SyncedLyrics: View {
    @Environment(AppModel.self) private var app
    let lyrics: Lyrics
    @State private var userScrolledAt = Date.distantPast

    var body: some View {
        // A line lights up a moment early, like karaoke, so the eye is there in time.
        let ms = Int64(app.player.position * 1000) + 250
        let current = lyrics.lines.lastIndex { $0.timeMs <= ms } ?? -1
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 140)
                    ForEach(Array(lyrics.lines.enumerated()), id: \.offset) { i, line in
                        Text(line.text.isEmpty ? "♪" : line.text)
                            .font(.system(size: 26, weight: .bold))
                            .foregroundStyle(i == current ? .white : .white.opacity(i < current ? 0.42 : 0.3))
                            .scaleEffect(i == current ? 1 : 0.9, anchor: .leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                            .onTapGesture { Haptics.tap(); app.player.seek(Double(line.timeMs) / 1000) }
                            .animation(.spring(response: 0.45, dampingFraction: 0.7), value: current)
                            .id(i)
                    }
                    Color.clear.frame(height: 140)
                }
            }
            .simultaneousGesture(DragGesture().onChanged { _ in userScrolledAt = Date() })
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.1), .init(color: .black, location: 0.82), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
            .onChange(of: current) { _, c in
                guard c >= 0, Date().timeIntervalSince(userScrolledAt) > 3 else { return }
                withAnimation(.spring(response: 0.7, dampingFraction: 0.9)) { proxy.scrollTo(c, anchor: .center) }
            }
            .onAppear { if current >= 0 { proxy.scrollTo(current, anchor: .center) } }
        }
    }
}

private struct PlainLyrics: View {
    let lyrics: Lyrics
    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(lyrics.lines.enumerated()), id: \.offset) { _, l in
                    Text(l.text).font(.system(size: 20, weight: .semibold)).foregroundStyle(.white.opacity(0.9))
                }
            }
            .padding(.vertical, 16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: Queue
struct QueueView: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        let p: Player = app.player
        List {
            if let t = p.current {
                Section("Сейчас играет") { QueueRow(track: t, current: true).listRowBackground(Color.white.opacity(0.06)) }
            }
            Section(p.shuffle ? "Дальше · вперемешку" : "Дальше") {
                ForEach(p.upNext, id: \.offset) { e in
                    QueueRow(track: e.track, current: false)
                        .contentShape(Rectangle())
                        .onTapGesture { Haptics.tap(); p.playAt(e.offset) }
                        .listRowBackground(Color.clear)
                }
                .onDelete { set in
                    let up = p.upNext
                    for i in set.sorted(by: >) where up.indices.contains(i) { p.remove(at: up[i].offset) }
                }
                .onMove { from, to in
                    let up = p.upNext
                    guard let f = from.first, up.indices.contains(f) else { return }
                    let target = to >= up.count ? (up.last?.offset ?? f) : up[to > f ? to - 1 : to].offset
                    p.move(from: up[f].offset, to: target)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }
}

private struct QueueRow: View {
    let track: Track
    let current: Bool
    var body: some View {
        HStack(spacing: 10) {
            CoverView(uri: track.coverUri, size: 40, radius: 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.fullTitle).lineLimit(1).foregroundStyle(current ? Theme.accent : .white)
                Text(track.artistLine).font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
            }
        }
    }
}

/// The deeper yellow the mix line starts from, toward the app's own.
private let mixGold = Color(red: 1, green: 0.62, blue: 0.04)

/// The player's seek bar, drawn by hand: thin, grows under the finger, the part mixed with the neighbour tinted.
/// The progress bar, the way Apple Music's goes: a thin line without a knob; under the finger it swells (taller,
/// out to the edges), and its times brighten and step down with it.
private struct SeekBar: View {
    let value: Double
    /// Shown between the times while tracks are being mixed (the transition's name).
    var badge: String?
    let elapsed: String
    let total: String
    let onScrub: (Double) -> Void
    let onDone: () -> Void
    @State private var touching = false
    /// Where the bar stood when the finger came down, and whether the finger has moved since.
    @State private var dragFrom: Double?
    @State private var moved = false
    private var v0: Double { min(1, max(0, value)) }

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { g in
                let pad = touching ? 0.0 : 9.0, w = g.size.width - 2 * pad
                let line = touching ? 16.0 : 7.0
                let v = min(1, max(0, value))
                ZStack(alignment: .leading) {
                    Rectangle().fill(.white.opacity(touching ? 0.24 : 0.16))
                    Rectangle().fill(Theme.accent.opacity(touching ? 1 : 0.88)).frame(width: w * v)
                        // The place is never animated: a jump (a swap, a skip) is shown as a jump.
                        .animation(nil, value: v)
                }
                // The played part ends square; the line's own ends are round.
                .frame(width: w, height: line)
                .clipShape(Capsule())
                // While tracks are being mixed the line glows, breathing. The breath is worked out from the clock,
                // not animated: an animation there also carried the glow's width, so at the swap (the place jumps
                // to the next track's start) a blurred ghost of the line slid back across the bar.
                .background {
                    if badge != nil {
                        TimelineView(.animation) { ctx in
                            let t = ctx.date.timeIntervalSinceReferenceDate
                            Capsule().fill(Theme.accent).frame(width: max(line, w * v), height: line)
                                .frame(width: w, alignment: .leading)
                                .blur(radius: 7)
                                .opacity(0.575 - 0.225 * cos(t * .pi / 1.2))
                        }
                        .transaction { $0.animation = nil }
                        .transition(.opacity)
                    }
                }
                .offset(x: pad)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                // The bar is dragged, not pointed at: it moves from where it was by as much as the finger moves
                // (the whole width is the whole track), and a touch alone seeks nowhere.
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        if dragFrom == nil { dragFrom = v0; touching = true }
                        let dx = v.translation.width
                        if !moved && abs(dx) < 4 { return }
                        moved = true
                        onScrub(min(1, max(0, (dragFrom ?? v0) + dx / g.size.width)))
                    }
                    .onEnded { _ in touching = false; dragFrom = nil; moved = false; onDone() })
            }
            .frame(height: 22)
            HStack {
                Text(elapsed)
                Spacer()
                Text(total)
            }
            .font(.caption.monospacedDigit().weight(touching ? .semibold : .regular))
            .foregroundStyle(touching ? Color.white : Theme.muted)
            .overlay {
                if let badge {
                    Shimmer(text: badge).transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
            }
            .animation(.easeInOut(duration: 0.5), value: badge)
            .padding(.horizontal, touching ? 0 : 9)
            .offset(y: touching ? 3 : 0)
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.72), value: touching)
        .sensoryFeedback(.impact(weight: .light), trigger: touching)
        .accessibilityElement()
        .accessibilityLabel("Перемотка")
        .accessibilityValue("\(elapsed) из \(total)")
    }
}

/// The transition's name under the bar: dim, with a brightness running through it letter by letter, left to
/// right, again and again (like Apple Music's «Микширование»).
private struct Shimmer: View {
    let text: String
    var body: some View {
        TimelineView(.animation) { ctx in
            let period = 2.2
            let p = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period * 2 - 0.5
            Text(text).font(.caption.weight(.semibold)).foregroundStyle(Theme.accent.opacity(0.35))
                .overlay {
                    Text(text).font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                        .mask(LinearGradient(colors: [.clear, .black, .black, .clear],
                                             startPoint: UnitPoint(x: p - 0.55, y: 0.5), endPoint: UnitPoint(x: p + 0.55, y: 0.5)))
                }
        }
    }
}

/// The player's cover. A new one comes in the way Apple Music's does: it is added onto the old one (plus-lighter), so
/// its bright parts show first through the old one's dark ones, and only then does the old one go. Over black, inside
/// one group, a cover at full strength is just itself.
private struct DissolvingCover: View {
    let id: String
    let uri: String?
    let size: CGFloat
    /// During an automix the change is slow, as long as the swap of the music; a skip is almost at once, as in Apple Music.
    let slow: Bool

    private struct Layer: Identifiable {
        let id = UUID()
        let track: String
        let uri: String?
        var strength: Double
    }
    @State private var layers: [Layer] = []

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.black)
            ForEach(layers.isEmpty ? [Layer(track: id, uri: uri, strength: 1)] : layers) { l in
                CoverView(uri: l.uri, size: size, radius: 14)
                    .opacity(l.strength)
                    .blendMode(.plusLighter)
            }
        }
        .frame(width: size, height: size)
        .compositingGroup()
        .onAppear { if layers.isEmpty { layers = [Layer(track: id, uri: uri, strength: 1)] } }
        .onChange(of: id) {
            let leaving = Set(layers.map(\.id))
            layers.append(Layer(track: id, uri: uri, strength: 0))
            let last = layers.count - 1
            withAnimation(.easeInOut(duration: slow ? 1.1 : 0.12)) { layers[last].strength = 1 }
            withAnimation(.easeInOut(duration: slow ? 1.0 : 0.15).delay(slow ? 0.7 : 0.05)) {
                for i in layers.indices where leaving.contains(layers[i].id) { layers[i].strength = 0 }
            } completion: {
                layers.removeAll { leaving.contains($0.id) }
            }
        }
    }
}

/// The cover, blurred over the whole screen; a new one fades in over the old.
private struct CoverBackdrop: View {
    let uri: String?
    let slow: Bool
    private struct Layer: Identifiable {
        let id = UUID()
        let uri: String?
        var shown: Double
    }
    @State private var layers: [Layer] = []

    var body: some View {
        ZStack {
            ForEach(layers.isEmpty ? [Layer(uri: uri, shown: 1)] : layers) { l in
                CoverView(uri: l.uri, size: 600, radius: 0).blur(radius: 80).opacity(l.shown)
            }
        }
        .saturation(1.3).brightness(-0.08).opacity(0.6)
        .onAppear { if layers.isEmpty { layers = [Layer(uri: uri, shown: 1)] } }
        .onChange(of: uri) {
            let leaving = Set(layers.map(\.id))
            layers.append(Layer(uri: uri, shown: 0))
            let last = layers.count - 1
            withAnimation(.easeInOut(duration: slow ? 1.4 : 0.45)) { layers[last].shown = 1 } completion: {
                layers.removeAll { leaving.contains($0.id) }
            }
        }
    }
}

/// «Далее»: what plays next and how the transition into it is going.
private struct UpNextCard: View {
    let mix: Mix
    let position: Double
    let onTap: () -> Void

    var body: some View {
        let status: String = switch mix.phase {
        case .preparing: "Далее · YaMUC готовит переход"
        case .ready:
            {
                let left = Int(ceil(max(0, mix.start - position)))
                return "Далее · переход через \(left / 60):\(String(format: "%02d", left % 60))"
            }()
        case .mixing: "\(mix.ramping ? "Сводим темп" : "Смешиваем") · \(mix.label.isEmpty ? "Бас-свап эквалайзером" : mix.label)"
        }
        Button { Haptics.tap(); onTap() } label: {
            HStack(spacing: 10) {
                CoverView(uri: mix.next.coverUri, size: 40, radius: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(status).font(.caption).foregroundStyle(.white.opacity(0.6)).lineLimit(1).monospacedDigit()
                        .contentTransition(.opacity)
                    Text(mix.next.fullTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "waveform").foregroundStyle(mix.phase == .mixing ? Theme.accent : .white.opacity(0.5))
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
            .overlay(alignment: .bottomLeading) {
                if mix.phase == .mixing {
                    GeometryReader { g in
                        LinearGradient(colors: [mixGold, Theme.accent], startPoint: .leading, endPoint: .trailing)
                            .frame(width: g.size.width).frame(height: 2)
                            .mask(alignment: .leading) { Rectangle().frame(width: g.size.width * mix.progress) }
                            .frame(maxHeight: .infinity, alignment: .bottom)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(PressStyle(scale: 0.97))
        .foregroundStyle(.white)
    }
}

/// Pulses a view a little on each beat of the playing track (`Player.beat()`), while `on`.
private struct BeatPulse: ViewModifier {
    @Environment(AppModel.self) private var app
    let amount: CGFloat
    let on: Bool
    func body(content: Content) -> some View {
        TimelineView(.animation(paused: !(on && app.player.playing))) { _ in
            content.scaleEffect(1 + amount * CGFloat(on ? app.player.beat() : 0))
        }
    }
}

extension View {
    func beatPulse(_ amount: CGFloat, on: Bool = true) -> some View { modifier(BeatPulse(amount: amount, on: on)) }
}
