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
private let diversity = [("favorite", "Любимое"), ("discover", "Незнакомое"), ("popular", "Популярное"), ("default", "Любое")]
private let mood = [("active", "Бодрое"), ("fun", "Весёлое"), ("calm", "Спокойное"), ("sad", "Грустное"), ("all", "Любое")]
private let language = [("russian", "Русский"), ("not-russian", "Иностранный"), ("any", "Любой")]

private func waveLabel(_ s: WaveSettings) -> String {
    [diversity.first { $0.0 == s.diversity && s.diversity != "default" }?.1,
     mood.first { $0.0 == s.mood && s.mood != "all" }?.1,
     language.first { $0.0 == s.language && s.language != "any" }?.1].compactMap { $0 }.joined(separator: " · ")
}

struct WaveCard: View {
    @Environment(AppModel.self) private var app
    @State private var sheet = false
    var body: some View {
        let wave = app.wave
        let playing = wave.active && app.player.playing
        Button { if wave.active { app.player.toggle() } else { wave.play() } } label: {
            ZStack(alignment: .leading) {
                WaveBlobs(moving: playing)
                LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .leading, endPoint: .trailing)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Моя волна").font(.system(size: 30, weight: .black)).foregroundStyle(.white)
                        Spacer()
                        Button { sheet = true } label: { Image(systemName: "slider.horizontal.3").font(.title3).foregroundStyle(.white).padding(8) }
                    }
                    let label = waveLabel(wave.settings)
                    Text(wave.active ? (app.player.current.map { "\($0.artistLine) — \($0.fullTitle)" } ?? "") : (label.isEmpty ? "Бесконечный поток под ваш вкус" : label))
                        .font(.subheadline).foregroundStyle(.white.opacity(0.85)).lineLimit(1)
                    Spacer(minLength: 4)
                    HStack {
                        if wave.mixBase && app.restore.enabled {
                            Text("без цензуры").font(.caption.bold()).foregroundStyle(.black)
                                .padding(.horizontal, 10).padding(.vertical, 5).background(.white.opacity(0.9), in: Capsule())
                        }
                        Spacer()
                        ZStack {
                            Circle().fill(.black).frame(width: 56, height: 56)
                            if wave.starting { ProgressView().tint(Theme.accent) }
                            else { Image(systemName: playing ? "pause.fill" : "play.fill").font(.title2).foregroundStyle(Theme.accent) }
                        }
                    }
                }
                .padding(18)
            }
            .frame(height: 180)
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
        .buttonStyle(PressStyle(scale: 0.97))
        .padding(.horizontal, 16).padding(.bottom, 8)
        .sheet(isPresented: $sheet) { WaveSettingsSheet().environment(app).presentationDetents([.medium, .large]) }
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

struct WaveSettingsSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var changed = false
    var body: some View {
        let wave = app.wave
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Настроить волну").font(.title2.bold())
                Text("Яндекс подберёт треки под выбранное").font(.footnote).foregroundStyle(Theme.muted)
                group("Характер", diversity, wave.settings.diversity) { var s = wave.settings; s.diversity = $0; wave.update(s) }
                group("Настроение", mood, wave.settings.mood) { var s = wave.settings; s.mood = $0; wave.update(s) }
                group("Язык", language, wave.settings.language) { var s = wave.settings; s.language = $0; wave.update(s) }
                Toggle(isOn: Binding(get: { wave.mixBase }, set: { changed = true; wave.setMixBase($0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Без цензуры").font(.headline)
                        Text("Подмешивать треки, которые Яндекс заблокировал: из базы мода, по артистам из волны").font(.footnote).foregroundStyle(Theme.muted)
                    }
                }
                .tint(Theme.accent)
                .padding(14).background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .padding(20)
        }
        .background(Theme.background)
        .task { if app.signedIn { await wave.loadSettings() } }
        .onDisappear { if changed && wave.active { wave.play() } }
    }

    private func group(_ title: String, _ options: [(String, String)], _ selected: String, _ pick: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.footnote.bold()).foregroundStyle(Theme.accent)
            FlowChips(items: options, selected: selected) { id in changed = true; pick(id) }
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
