import SwiftUI

/// The mini player on the system tab bar (iOS 26.1 and later), as in Apple Music: above the tabs, or between
/// the current tab and search when scrolling down has folded the bar. The bar gives it its glass.
@available(iOS 26.1, *)
struct AccessoryPlayer: View {
    @Environment(AppModel.self) private var app
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    var hidden = false
    var onFrame: (CGRect) -> Void = { _ in }
    var onCoverFrame: (CGRect) -> Void = { _ in }
    let onOpen: () -> Void
    var body: some View {
        if let t = app.player.current {
            MiniRow(track: t, style: placement == .inline ? .inline : .bar, onCoverFrame: onCoverFrame)
                .contentShape(Rectangle())
                .onTapGesture(perform: onOpen)
                .gesture(DragGesture(minimumDistance: 20).onEnded { v in if v.translation.height < -30 { onOpen() } })
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { onFrame($0) }
                .opacity(hidden ? 0 : 1)
                .allowsHitTesting(!hidden)
        }
    }
}

struct MiniPlayer: View {
    @Environment(AppModel.self) private var app
    /// The full player's card is on screen and stands in for this one.
    var hidden = false
    var onFrame: (CGRect) -> Void = { _ in }
    var onCoverFrame: (CGRect) -> Void = { _ in }
    let onOpen: () -> Void
    var body: some View {
        if let t = app.player.current {
            MiniRow(track: t, onCoverFrame: onCoverFrame)
                .glassSurface(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .onTapGesture(perform: onOpen)
                .gesture(DragGesture(minimumDistance: 20).onEnded { v in if v.translation.height < -30 { onOpen() } })
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { onFrame($0) }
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
    var onCoverFrame: (CGRect) -> Void = { _ in }
    var body: some View {
        let t = track
        let card = style == .card
        HStack(spacing: style == .inline ? 8 : 10) {
            CoverView(uri: t.coverUri, size: card ? 42 : style == .bar ? 32 : 28, radius: card ? 14 : 7)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { onCoverFrame($0) }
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
            Button { app.player.toggle() } label: {
                Image(systemName: app.player.playing ? "pause.fill" : "play.fill").font(card ? .title2 : .title3).frame(width: card ? 40 : 34, height: 40)
            }
            // The folded bar has room for play only, as in Apple Music.
            if style != .inline {
                Button { app.player.next() } label: { Image(systemName: "forward.fill").font(card ? .title3 : .body).frame(width: card ? 36 : 32, height: 40) }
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
            ZStack(alignment: .topLeading) {
                Color.black.opacity(open ? 0.5 * max(0, 1 - drag / 600) : 0)
                Color.clear
                    .frame(width: card.width, height: card.height)
                    .glass(shape)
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
                        MiniRow(track: t, showCover: !hero, style: start.height < 52 ? (start.width < 260 ? .inline : .bar) : .card)
                            .frame(width: start.width, height: start.height)
                            .offset(x: card.minX, y: card.minY)
                            .opacity(open ? 0 : 1)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: full.width, height: full.height, alignment: .topLeading)
                .mask(alignment: .topLeading) { shape.frame(width: card.width, height: card.height).offset(x: card.minX, y: card.minY) }
                if hero, let t = app.player.current, let c = coverFrame {
                    let r = open ? c.offsetBy(dx: 0, dy: drag) : miniCover
                    CoverView(uri: t.coverUri, size: 360, radius: 0)
                        .scaleEffect(r.width / 360)
                        .frame(width: r.width, height: r.height)
                        // The mini player's own corner when landing (7 on the thin bar, 14 on the card), else a 28pt
                        // cover with a 14pt corner reads as a circle until the mini player's cover takes over.
                        .clipShape(RoundedRectangle(cornerRadius: open ? 14 : (miniCover.width >= 40 ? 14 : 7), style: .continuous))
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
                    Button { close() } label: { Image(systemName: "chevron.down").font(.title3.weight(.semibold)).frame(width: 44, height: 44) }
                    Spacer()
                    Capsule().fill(Color(white: 0.4)).frame(width: 36, height: 5)
                    Spacer()
                    Menu { TrackMenu(track: t).environment(\.navigate) { r in close(); onNavigate(r) } } label: {
                        Image(systemName: "ellipsis").font(.title3).frame(width: 44, height: 44)
                    }
                }
                .padding(.horizontal, 8)

                ZStack {
                    switch pane {
                    case .cover:
                        CoverView(uri: t.coverUri, size: min(UIScreen.main.bounds.width - 48, 360), radius: 14)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("fullPlayer")) } action: { coverFrame = $0 }
                            .opacity(hideCover ? 0 : 1)
                            .shadow(color: .black.opacity(0.6), radius: 24, y: 12)
                            .scaleEffect(p.playing ? 1 : 0.88)
                            .animation(.spring(response: 0.5, dampingFraction: 0.65), value: p.playing)
                            .beatPulse(0.01)
                            .id(t.id)
                            .transition(nextShown != nil ? .opacity : .asymmetric(insertion: .move(edge: p.direction > 0 ? .trailing : .leading).combined(with: .opacity), removal: .opacity))
                    case .lyrics: LyricsView(track: t).padding(.horizontal, 20)
                    case .queue: QueueView()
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
                                Button(t.artistLine) { close(); onNavigate(.artist(a.id)) }.foregroundStyle(Theme.muted).lineLimit(1)
                            } else { Text(t.artistLine).foregroundStyle(Theme.muted).lineLimit(1) }
                        }
                    }
                    Spacer()
                    if app.account != nil {
                        let liked = app.likes.contains(t.id)
                        Button { app.setLiked(t, !liked) } label: {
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
                    // While the tracks are being mixed the bar is tinted from yellow to red (not before): on the old
                    // track from where the mix starts to its very end, on the new one from its start to where the mix ends.
                    let zone: ClosedRange<Double>? = {
                        guard let m = mix, m.phase == .mixing, duration > 0 else { return nil }
                        let a = nextShown != nil ? 0 : min(1, max(0, m.start / duration))
                        let b = nextShown != nil ? min(1, max(0, m.nextEnd / duration)) : 1
                        return a < b ? a...b : nil
                    }()
                    SeekBar(value: duration > 0 ? (scrubbing ?? position) / duration : 0, zone: zone) { f in
                        if !mixing { scrubbing = f * duration }
                    } onDone: {
                        if let s = scrubbing { p.seek(s) }
                        scrubbing = nil
                    }
                    HStack {
                        Text(formatDuration(Int64((scrubbing ?? position) * 1000))).font(.caption.monospacedDigit())
                        Spacer()
                        Text(formatDuration(Int64(duration * 1000))).font(.caption.monospacedDigit())
                    }
                    .foregroundStyle(Theme.muted)
                }
                .padding(.horizontal, 24).padding(.top, 8)

                HStack {
                    Button { p.toggleShuffle() } label: { Image(systemName: "shuffle").foregroundStyle(p.shuffle ? Theme.accent : Theme.muted) }
                    Spacer()
                    Button { p.previous() } label: { Image(systemName: "backward.fill").font(.title) }
                    Spacer()
                    Button { p.toggle() } label: {
                        ZStack {
                            MixRing(progress: mixing ? mix?.progress : nil)
                            // The button pulses a little on each beat, together with the cover.
                            ZStack {
                                Circle().fill(Theme.accent).frame(width: 72, height: 72)
                                if p.buffering && !p.playing { ProgressView().tint(.black) }
                                else { Image(systemName: p.playing ? "pause.fill" : "play.fill").font(.system(size: 30)).foregroundStyle(.black).contentTransition(.symbolEffect(.replace)) }
                            }
                            // While tracks are being mixed the button steps back, and the ring runs around it.
                            .scaleEffect(mixing ? 0.8 : 1)
                            .animation(.spring(response: 0.5, dampingFraction: 0.75), value: mixing)
                            .beatPulse(0.03)
                        }
                    }
                    .buttonStyle(PressStyle(scale: 0.9))
                    Spacer()
                    Button { p.next() } label: { Image(systemName: "forward.fill").font(.title) }.disabled(!p.hasNext)
                    Spacer()
                    Button { p.cycleRepeat() } label: {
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
                    CoverView(uri: t.coverUri, size: 600).blur(radius: 80).opacity(0.45).allowsHitTesting(false)
                    LinearGradient(colors: [.clear, Theme.background.opacity(0.9)], startPoint: .top, endPoint: .bottom)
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
        Button(action: onTap) {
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
            Button("Удалить", role: .destructive) { store.remove(track.id) }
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
                            .onTapGesture { app.player.seek(Double(line.timeMs) / 1000) }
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
                        .onTapGesture { p.playAt(e.offset) }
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

private let mixPink = Color(red: 1, green: 0.37, blue: 0.64)
private let mixRed = Color(red: 1, green: 0.23, blue: 0.23)

/// The player's seek bar, drawn by hand: thin, grows under the finger, the part mixed with the neighbour tinted.
private struct SeekBar: View {
    let value: Double
    var zone: ClosedRange<Double>?
    let onScrub: (Double) -> Void
    let onDone: () -> Void
    @State private var touching = false

    var body: some View {
        GeometryReader { g in
            let pad = 9.0, w = g.size.width - 2 * pad
            let line = touching ? 8.0 : 4.0, thumb = touching ? 18.0 : 12.0
            let x = pad + w * min(1, max(0, value))
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.18)).frame(width: w, height: line).offset(x: pad)
                if let zone {
                    let z0 = pad + w * zone.lowerBound, z1 = pad + w * zone.upperBound
                    Capsule().fill(LinearGradient(colors: [Theme.accent, mixRed], startPoint: .leading, endPoint: .trailing))
                        .frame(width: z1 - z0, height: line).offset(x: z0).opacity(0.45)
                }
                Capsule().fill(Theme.accent).frame(width: max(line, x - pad), height: line).offset(x: pad)
                if let zone, x > pad + w * zone.lowerBound {
                    let z0 = pad + w * zone.lowerBound, z1 = pad + w * zone.upperBound
                    Capsule().fill(LinearGradient(colors: [Theme.accent, mixRed], startPoint: .leading, endPoint: .trailing))
                        .frame(width: z1 - z0, height: line)
                        .mask(alignment: .leading) { Rectangle().frame(width: min(x, z1) - z0) }
                        .offset(x: z0)
                }
                Circle().fill(.white).frame(width: thumb, height: thumb).shadow(color: .black.opacity(0.3), radius: 1, y: 1)
                    .offset(x: x - thumb / 2)
            }
            .frame(maxHeight: .infinity)
            .animation(.easeInOut(duration: 0.6), value: zone == nil)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in touching = true; onScrub(min(1, max(0, (v.location.x - pad) / w))) }
                .onEnded { _ in touching = false; onDone() })
            .animation(.easeOut(duration: 0.15), value: touching)
        }
        .frame(height: 32)
        .accessibilityElement()
        .accessibilityLabel("Перемотка")
        .accessibilityValue("\(Int(value * 100)) %")
    }
}

/// While tracks are being mixed a yellow-to-pink ring fills around the play button.
private struct MixRing: View {
    let progress: Double?
    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.14), lineWidth: 3)
            Circle().trim(from: 0, to: progress ?? 0)
                .stroke(AngularGradient(colors: [Theme.accent, mixPink, mixRed, Theme.accent], center: .center), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            // A white dot leads the ring.
            Circle().fill(.white).frame(width: 7, height: 7)
                .frame(width: 86, height: 86, alignment: .top).offset(y: -2)
                .rotationEffect(.degrees(360 * (progress ?? 0)))
        }
        .frame(width: 86, height: 86)
        .opacity(progress == nil ? 0 : 1)
        .animation(.easeInOut(duration: 0.4), value: progress == nil)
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
        Button(action: onTap) {
            HStack(spacing: 10) {
                CoverView(uri: mix.next.coverUri, size: 40, radius: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(status).font(.caption).foregroundStyle(.white.opacity(0.6)).lineLimit(1).monospacedDigit()
                        .contentTransition(.opacity)
                    Text(mix.next.fullTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "waveform").foregroundStyle(mix.phase == .mixing ? mixPink : .white.opacity(0.5))
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
            .overlay(alignment: .bottomLeading) {
                if mix.phase == .mixing {
                    GeometryReader { g in
                        LinearGradient(colors: [Theme.accent, mixPink], startPoint: .leading, endPoint: .trailing)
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
