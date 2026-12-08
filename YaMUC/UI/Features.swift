import SwiftUI

// MARK: Скачанные
struct DownloadsScreen: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        let list = app.store.downloads
        Group {
            if list.isEmpty {
                MessageView(icon: "arrow.down.circle", text: "Скачанные треки играют без интернета. Скачайте трек из его меню или весь альбом кнопкой рядом с «Слушать».")
            } else {
                List {
                    Group {
                        PlayButtons(tracks: list, showDownload: false)
                        Text("\(tracksWord(list.count)) · \(formatSize(app.store.downloadsSize)) · играют без интернета")
                            .font(.footnote).foregroundStyle(Theme.muted).padding(.horizontal, 16).padding(.bottom, 4)
                    }
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)
                    Section {
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, t in
                            TrackRow(track: t) { app.player.play(list, i) }
                                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)
                        }
                        .onDelete { set in set.map { list[$0].id }.forEach(app.store.remove) }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if !app.connectivity.online {
                Label("Нет интернета — играют скачанные треки", systemImage: "icloud.slash")
                    .font(.subheadline).foregroundStyle(.white).symbolRenderingMode(.multicolor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(Color(red: 0.16, green: 0.14, blue: 0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.horizontal, 16).padding(.vertical, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut, value: app.connectivity.online)
        .background(Theme.background)
        .navigationTitle("Скачанные").navigationBarTitleDisplayMode(.inline)
    }
}

/// Downloaded, downloading or failed: a small mark next to the duration.
struct DownloadMark: View {
    @Environment(AppModel.self) private var app
    let id: String
    var body: some View {
        switch app.store.states[id] {
        case .running(let p):
            ZStack {
                Circle().stroke(Color.white.opacity(0.15), lineWidth: 2)
                Circle().trim(from: 0, to: max(0.04, p)).stroke(Theme.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round)).rotationEffect(.degrees(-90))
            }
            .frame(width: 14, height: 14).animation(.linear(duration: 0.2), value: p)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").font(.caption).foregroundStyle(.red)
        case nil:
            if app.store.isDownloaded(id) { Image(systemName: "arrow.down.circle.fill").font(.caption).foregroundStyle(Theme.accent) }
        }
    }
}

// MARK: Эквалайзер
struct EqualizerScreen: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        let eq = app.equalizer
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Эквалайзер").font(.headline)
                        Text(eq.title).font(.footnote).foregroundStyle(Theme.muted)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(get: { eq.enabled }, set: { eq.setEnabled($0) })).labelsHidden().tint(Theme.accent)
                }
                .padding(14).background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                EqCurve(gains: eq.gains).frame(height: 110).opacity(eq.enabled ? 1 : 0.35)
                Text("Пресеты").font(.footnote.bold()).foregroundStyle(Theme.accent)
                FlowChips(items: Equalizer.presets.map { ($0.id, $0.title) } + [("custom", "Свой")], selected: eq.enabled ? eq.preset : "") { id in
                    if let p = Equalizer.presets.first(where: { $0.id == id }) { eq.choose(p) } else { eq.setEnabled(true) }
                }
                .opacity(eq.enabled ? 1 : 0.35)
                HStack(alignment: .bottom, spacing: 0) {
                    ForEach(0..<5, id: \.self) { i in
                        VStack(spacing: 6) {
                            let g = eq.gains[i]
                            Text((g > 0 ? "+" : "") + "\(Int(g.rounded())) дБ").font(.caption).foregroundStyle(g != 0 ? Theme.accent : Theme.muted)
                            GainSlider(value: g) { eq.setGain(i, $0) }
                            Text(Self.hz(Equalizer.freqs[i])).font(.caption2).foregroundStyle(Theme.muted)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .frame(height: 230).opacity(eq.enabled ? 1 : 0.35)
            }
            .padding(16)
        }
        .background(Theme.background)
        .navigationTitle("Эквалайзер").navigationBarTitleDisplayMode(.inline)
    }

    static func hz(_ f: Double) -> String {
        f >= 1000 ? (f.truncatingRemainder(dividingBy: 1000) == 0 ? "\(Int(f / 1000)) кГц" : String(format: "%.1f кГц", f / 1000)) : "\(Int(f)) Гц"
    }
}

/// The curve through the five bands, animated between presets.
private struct EqCurve: View, Animatable {
    var gains: [Float]
    var animatableData: AnimatableVector {
        get { AnimatableVector(gains.map(Double.init)) }
        set { gains = newValue.values.map(Float.init) }
    }
    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let pts = gains.enumerated().map { i, g in CGPoint(x: w * (0.08 + 0.84 * CGFloat(i) / 4), y: h / 2 - CGFloat(g / Equalizer.maxDB) * h * 0.42) }
            var mid = Path(); mid.move(to: CGPoint(x: 0, y: h / 2)); mid.addLine(to: CGPoint(x: w, y: h / 2))
            ctx.stroke(mid, with: .color(.white.opacity(0.08)), lineWidth: 1)
            var line = Path()
            line.move(to: CGPoint(x: 0, y: pts[0].y)); line.addLine(to: pts[0])
            for i in 1..<pts.count {
                let a = pts[i - 1], b = pts[i], mx = (a.x + b.x) / 2
                line.addCurve(to: b, control1: CGPoint(x: mx, y: a.y), control2: CGPoint(x: mx, y: b.y))
            }
            line.addLine(to: CGPoint(x: w, y: pts[4].y))
            var fill = line; fill.addLine(to: CGPoint(x: w, y: h)); fill.addLine(to: CGPoint(x: 0, y: h)); fill.closeSubpath()
            ctx.fill(fill, with: .linearGradient(Gradient(colors: [Theme.accent.opacity(0.35), .clear]), startPoint: .zero, endPoint: CGPoint(x: 0, y: h)))
            ctx.stroke(line, with: .color(Theme.accent), style: StrokeStyle(lineWidth: 3, lineCap: .round))
            for p in pts {
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)), with: .color(.black))
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)), with: .color(Theme.accent))
            }
        }
        .background(Color(white: 0.094), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .animation(.spring(response: 0.5, dampingFraction: 0.7), value: gains)
    }
}

struct AnimatableVector: VectorArithmetic {
    var values: [Double]
    init(_ v: [Double]) { values = v }
    static var zero: AnimatableVector { AnimatableVector([]) }
    private static func combine(_ a: AnimatableVector, _ b: AnimatableVector, _ f: (Double, Double) -> Double) -> AnimatableVector {
        let n = max(a.values.count, b.values.count)
        return AnimatableVector((0..<n).map { f($0 < a.values.count ? a.values[$0] : 0, $0 < b.values.count ? b.values[$0] : 0) })
    }
    static func + (a: Self, b: Self) -> Self { combine(a, b, +) }
    static func - (a: Self, b: Self) -> Self { combine(a, b, -) }
    mutating func scale(by rhs: Double) { values = values.map { $0 * rhs } }
    var magnitudeSquared: Double { values.reduce(0) { $0 + $1 * $1 } }
}

/// A vertical slider for one band: drag or tap.
private struct GainSlider: View {
    let value: Float
    let onChange: (Float) -> Void
    var body: some View {
        GeometryReader { g in
            let h = g.size.height, x = g.size.width / 2
            let y = h / 2 - CGFloat(value / Equalizer.maxDB) * h / 2
            ZStack {
                Capsule().fill(Color.white.opacity(0.15)).frame(width: 4).position(x: x, y: h / 2).frame(height: h)
                Path { p in p.move(to: CGPoint(x: x, y: h / 2)); p.addLine(to: CGPoint(x: x, y: y)) }
                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                Circle().fill(.white).frame(width: 20, height: 20).overlay(Circle().fill(Theme.accent).frame(width: 8)).position(x: x, y: y)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let db = Float((0.5 - v.location.y / h) * 2) * Equalizer.maxDB
                onChange((min(Equalizer.maxDB, max(-Equalizer.maxDB, db)) * 2).rounded() / 2)
            })
            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: value)
        }
    }
}

/// Chips that wrap onto new lines.
struct FlowChips: View {
    let items: [(String, String)]
    let selected: String
    let onTap: (String) -> Void
    var body: some View {
        Flow(spacing: 8) {
            ForEach(items, id: \.0) { id, title in
                Button { onTap(id) } label: {
                    Text(title).font(.subheadline.weight(.medium)).padding(.horizontal, 14).padding(.vertical, 8)
                        .background(selected == id ? Theme.accent : Theme.card, in: Capsule())
                        .foregroundStyle(selected == id ? .black : .white)
                }
                .buttonStyle(PressStyle(scale: 0.93))
            }
        }
        .animation(.spring(response: 0.3), value: selected)
    }
}

private struct Flow: Layout {
    var spacing: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 360
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
        for s in subviews {
            let z = s.sizeThatFits(.unspecified)
            if x > 0 && x + z.width > w { x = 0; y += line + spacing; line = 0 }
            x += z.width + spacing; line = max(line, z.height)
        }
        return CGSize(width: w, height: y + line)
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = b.minX, y = b.minY, line: CGFloat = 0
        for s in subviews {
            let z = s.sizeThatFits(.unspecified)
            if x > b.minX && x + z.width > b.maxX { x = b.minX; y += line + spacing; line = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(z))
            x += z.width + spacing; line = max(line, z.height)
        }
    }
}

// MARK: Моя волна
// «Любое» first: it is the default, so the chosen chip shows before the line is scrolled.
private let diversity = [("default", "Любое"), ("favorite", "Любимое"), ("discover", "Незнакомое"), ("popular", "Популярное")]
private let mood = [("all", "Любое"), ("active", "Бодрое"), ("fun", "Весёлое"), ("calm", "Спокойное"), ("sad", "Грустное")]
private let language = [("any", "Любой"), ("russian", "Русский"), ("not-russian", "Иностранный")]

private func waveLabel(_ s: WaveSettings) -> String {
    [diversity.first { $0.0 == s.diversity && s.diversity != "default" }?.1,
     mood.first { $0.0 == s.mood && s.mood != "all" }?.1,
     language.first { $0.0 == s.language && s.language != "any" }?.1].compactMap { $0 }.joined(separator: " · ")
}

/// «Моя волна» as its own tab: the moving colours fill the top of the screen, the bars of the tab's icon
/// dance while the wave plays, and the wave's settings sit right under the button.
struct WaveScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.navigate) private var navigate
    @Environment(\.openLogin) private var openLogin
    @State private var restart: Task<Void, Never>?

    var body: some View {
        let wave = app.wave
        let playing = wave.active && app.player.playing
        GeometryReader { g in
            let top = g.safeAreaInsets.top
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ZStack(alignment: .top) {
                        WaveBlobs(moving: playing)
                        LinearGradient(colors: [.clear, .clear, Theme.background], startPoint: .top, endPoint: .bottom)
                        VStack(spacing: 12) {
                            Spacer(minLength: 0)
                            WaveBars(playing: playing).frame(height: 64)
                            Text("Моя волна").font(.system(size: 44, weight: .black)).foregroundStyle(.white)
                            Text(subtitle).font(.subheadline.weight(.medium)).foregroundStyle(.white.opacity(0.85))
                                .lineLimit(1).padding(.horizontal, 32)
                                .contentTransition(.opacity)
                            Button {
                                Haptics.play()
                                if wave.active { app.player.toggle() } else if app.signedIn { wave.play() } else { openLogin() }
                            } label: {
                                ZStack {
                                    Circle().fill(Theme.accent).frame(width: 78, height: 78)
                                        .shadow(color: Theme.accent.opacity(0.45), radius: playing ? 22 : 10)
                                    if wave.starting { ProgressView().tint(.black) }
                                    else {
                                        Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 30, weight: .bold)).foregroundStyle(.black)
                                            .contentTransition(.symbolEffect(.replace))
                                    }
                                }
                                // A little pulse on each beat of the track, instead of rings.
                                .beatPulse(0.035, on: playing)
                            }
                            .buttonStyle(PressStyle(scale: 0.9))
                            .accessibilityLabel(playing ? "Пауза" : "Слушать волну")
                            .padding(.top, 6)
                            if wave.mixBase && app.restore.enabled {
                                Text("без цензуры").font(.caption.bold()).foregroundStyle(.black)
                                    .padding(.horizontal, 10).padding(.vertical, 4).background(.white.opacity(0.9), in: Capsule())
                                    .padding(.top, 4)
                            }
                            Spacer().frame(height: 18)
                        }
                        HStack {
                            Spacer()
                            Button { Haptics.tap(); navigate(.settings) } label: { Image(systemName: "gearshape.fill").font(.title2).foregroundStyle(.white) }
                        }
                        .padding(.horizontal, 16).padding(.top, top + 12)
                    }
                    .frame(height: 470 + top)
                    .animation(.easeInOut(duration: 0.25), value: subtitle)
                    if !app.signedIn { LoginCard().padding(.bottom, 8) }
                    settings
                }
                .padding(.bottom, 24)
            }
            .ignoresSafeArea(edges: .top)
        }
        .background(Theme.background)
        .toolbar(.hidden, for: .navigationBar)
        .task { if app.signedIn { await app.wave.loadSettings() } }
    }

    private var subtitle: String {
        let wave = app.wave
        if wave.active, let t = app.player.current { return "\(t.artistLine) — \(t.fullTitle)" }
        let label = waveLabel(wave.settings)
        return label.isEmpty ? "Бесконечный поток под ваш вкус" : label
    }

    private var settings: some View {
        let wave = app.wave
        return VStack(alignment: .leading, spacing: 16) {
            Text("Настроить волну").font(.title3.bold())
            group("Характер", diversity, wave.settings.diversity) { var s = wave.settings; s.diversity = $0; wave.update(s) }
            group("Настроение", mood, wave.settings.mood) { var s = wave.settings; s.mood = $0; wave.update(s) }
            group("Язык", language, wave.settings.language) { var s = wave.settings; s.language = $0; wave.update(s) }
            Toggle(isOn: Binding(get: { wave.mixBase }, set: { Haptics.tap(); wave.setMixBase($0); changed() })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Без цензуры").font(.headline)
                    Text("Подмешивать треки, которые Яндекс заблокировал: из базы мода, по артистам из волны").font(.footnote).foregroundStyle(Theme.muted)
                }
            }
            .tint(Theme.accent)
            .padding(14).background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .padding(.horizontal, 16).padding(.top, 8)
    }

    private func group(_ title: String, _ options: [(String, String)], _ selected: String, _ pick: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.footnote.bold()).foregroundStyle(Theme.accent)
            OptionCarousel(options: options, selected: selected) { pick($0); changed() }
                .padding(.horizontal, -16)
        }
    }

    /// A playing wave picks up new settings by starting over, once the taps stop.
    private func changed() {
        guard app.wave.active else { return }
        restart?.cancel()
        restart = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            if !Task.isCancelled { app.wave.play() }
        }
    }
}

/// One wave setting as a carousel: the chosen option is a big yellow capsule in the middle with a soft glow, its
/// neighbours peek in at the sides. A swipe (or a tap on a neighbour) moves to an option and chooses it once the
/// row stops; dots below say which of how many.
private struct OptionCarousel: View {
    let options: [(String, String)]
    let selected: String
    let pick: (String) -> Void
    @State private var position: String?
    @State private var settle: Task<Void, Never>?
    private let page: CGFloat = 176

    var body: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(options, id: \.0) { id, name in
                        Button { withAnimation(.snappy) { position = id } } label: {
                            ZStack {
                                Capsule().fill(Color(white: 0.11)).overlay(Capsule().strokeBorder(.white.opacity(0.06)))
                                Text(name).font(.system(size: 17, weight: .medium)).foregroundStyle(.white.opacity(0.45))
                                // The chosen look fades in as the option reaches the middle.
                                ZStack {
                                    Capsule().fill(Theme.accent).shadow(color: Theme.accent.opacity(0.55), radius: 16)
                                    Text(name).font(.system(size: 18, weight: .bold)).foregroundStyle(.black)
                                }
                                .scrollTransition(.interactive, axis: .horizontal) { c, phase in c.opacity(1 - min(1, abs(phase.value) * 1.4)) }
                            }
                            .lineLimit(1)
                            .frame(width: page, height: 54)
                        }
                        .buttonStyle(.plain)
                        .scrollTransition(.interactive, axis: .horizontal) { c, phase in c.scaleEffect(1 - 0.16 * min(1, abs(phase.value))) }
                        .accessibilityLabel(name)
                        .accessibilityAddTraits(id == selected ? [.isButton, .isSelected] : .isButton)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $position, anchor: .center)
            .contentMargins(.horizontal, (UIScreen.main.bounds.width - page) / 2, for: .scrollContent)
            .scrollClipDisabled()
            .frame(height: 70)
            .sensoryFeedback(.selection, trigger: position)
            HStack(spacing: 8) {
                ForEach(options, id: \.0) { id, _ in
                    Circle().fill(id == (position ?? selected) ? Theme.accent : .white.opacity(0.18)).frame(width: 7, height: 7)
                }
            }
            .frame(maxWidth: .infinity)
            .animation(.easeInOut(duration: 0.2), value: position)
        }
        .onAppear { if position == nil { position = selected } }
        // The settings came from Yandex (or changed elsewhere): the row follows.
        .onChange(of: selected) { _, new in if settle == nil && position != new { withAnimation(.snappy) { position = new } } }
        .onChange(of: position) { _, new in
            guard let new, new != selected else { return }
            settle?.cancel()
            settle = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350_000_000)
                if !Task.isCancelled { Haptics.tap(); pick(new) }
                settle = nil
            }
        }
    }
}

/// The five bars of the tab's icon, dancing while the wave plays.
private struct WaveBars: View {
    let playing: Bool
    private static let rest: [CGFloat] = [0.27, 0.65, 1, 0.57, 0.22]
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !playing)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            GeometryReader { g in
                HStack(alignment: .center, spacing: g.size.height * 0.09) {
                    ForEach(0..<5, id: \.self) { i in
                        let k = playing ? 0.3 + 0.7 * abs(sin(t * (2.1 + Double(i) * 0.37) + Double(i) * 1.3)) : Self.rest[i]
                        Capsule().fill(Theme.accent)
                            .frame(width: g.size.height * 0.15, height: max(g.size.height * 0.15, g.size.height * k))
                    }
                }
                .frame(width: g.size.width, height: g.size.height)
            }
            .animation(.spring(response: 0.4, dampingFraction: 0.7), value: playing)
        }
        .accessibilityHidden(true)
    }
}

private struct WaveBlobs: View {
    let moving: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !moving)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            Canvas { ctx, size in
                func blob(_ c: Color, _ x: CGFloat, _ y: CGFloat, _ r: CGFloat) {
                    ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)),
                             with: .radialGradient(Gradient(colors: [c, c.opacity(0)]), center: CGPoint(x: x, y: y), startRadius: 0, endRadius: r))
                }
                let w = size.width, h = size.height, k = moving ? t : 0
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(red: 0.1, green: 0.08, blue: 0.02)))
                blob(Theme.accent.opacity(0.9), w * (0.3 + 0.1 * sin(k * 0.6)), h * (0.4 + 0.15 * cos(k * 0.5)), h * 1.1)
                blob(Color(red: 0.95, green: 0.35, blue: 0.2).opacity(0.85), w * (0.75 + 0.08 * cos(k * 0.45)), h * (0.5 + 0.2 * sin(k * 0.7)), h * 0.95)
                blob(Color(red: 0.75, green: 0.15, blue: 0.5).opacity(0.7), w * (0.9 + 0.05 * sin(k * 0.8)), h * (1.0 + 0.1 * cos(k * 0.6)), h * 0.8)
            }
        }
    }
}

// MARK: Обновление
struct UpdateBanner: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openURL) private var openURL
    var body: some View {
        if let r = app.updates.available {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Доступна YaMUC \(r.version)").font(.headline)
                        Text("У вас \(app.updates.current). Скачайте файл и откройте его в AltStore или SideStore — версия встанет поверх этой.")
                            .font(.footnote).foregroundStyle(Theme.muted)
                    }
                    Spacer()
                    Button { withAnimation { app.updates.dismiss() } } label: { Image(systemName: "xmark").foregroundStyle(Theme.muted).padding(4) }
                }
                if !r.notes.isEmpty { Text(r.notes).font(.footnote).lineLimit(4) }
                HStack {
                    Button { openURL(r.file) } label: {
                        Text("Скачать").font(.subheadline.bold()).padding(.horizontal, 16).padding(.vertical, 8).background(Theme.accent, in: Capsule()).foregroundStyle(.black)
                    }
                    Button("Что нового") { openURL(r.page) }.font(.subheadline).foregroundStyle(Theme.accent)
                }
                .buttonStyle(PressStyle())
            }
            .padding(14)
            .glass(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .padding(.horizontal, 12)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}
