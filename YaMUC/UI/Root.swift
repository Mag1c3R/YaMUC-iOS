import SwiftUI

@main
struct YaMUCApp: App {
    @State private var app = AppModel.shared
    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
    }
}

private final class MiniFrames { let mini = FrameProbe(); let cover = FrameProbe() }

private struct TabItem: Identifiable { let id: Int; let title: String; let icon: String }
// The same drawings as on Android (res/drawable/ic_tab_*.xml).
private let tabs = [TabItem(id: 0, title: "Волна", icon: "tab-wave"), TabItem(id: 1, title: "Главная", icon: "tab-home"),
                    TabItem(id: 2, title: "Коллекция", icon: "tab-collection"), TabItem(id: 3, title: "Поиск", icon: "tab-search")]
private let searchTab = 3

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab = 1
    @State private var paths: [[Route]] = [[], [], [], []]
    @State private var loginOpen = false
    // The full player is a card over everything that grows out of the mini player and shrinks back into it.
    @State private var playerShown = false
    @State private var playerOpen = false
    @State private var playerDrag: CGFloat = 0
    @State private var hero = false
    /// Where the mini player and its cover are. Kept out of SwiftUI's state: the system accessory relays out
    /// whenever the root view changes, and reporting its frame back into state would loop forever.
    @State private var frames = MiniFrames()
    @State private var coverFrame: CGRect?

    /// Settings and what opens from them cover the whole screen, without the tabs and the mini player, as on Android.
    private var barsHidden: Bool { paths[tab].contains { $0 == .settings || $0 == .equalizer } }

    var body: some View {
        ZStack(alignment: .top) {
            if #available(iOS 26.1, *) { systemTabs } else { ownTabs }
            UpdateBanner().padding(.top, 4)
            if playerShown {
                PlayerLayer(open: playerOpen, drag: $playerDrag, mini: frames.mini.rect, miniCover: frames.cover.rect, hero: hero,
                            coverFrame: $coverFrame, onClose: closePlayer) { route in paths[tab].append(route) }
            }
            if let toast = app.toast {
                Text(toast).font(.subheadline).padding(.horizontal, 16).padding(.vertical, 10)
                    .background(Color(white: 0.18), in: Capsule()).padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.35), value: app.toast)
        .animation(.spring(response: 0.4), value: app.updates.available)
        .task { _ = await app.updates.check() }
        // Without internet the app opens the downloaded tracks, which play offline: at start, and when it comes
        // back to the front still offline while on a tab that needs the network. Coming back online moves nothing.
        .task { if !(await app.connectivity.check()) { openDownloads() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && !app.connectivity.online && tab != 2 && paths[tab].isEmpty { openDownloads() }
        }
        .background(Theme.background.ignoresSafeArea())
        .background(ServiceHostView(host: app.restore.host).frame(width: 1, height: 1).allowsHitTesting(false))
        .environment(\.openLogin) { loginOpen = true }
        .sheet(isPresented: $loginOpen) { LoginView().environment(app) }
    }

    /// iOS 26.1 and later: the system tab bar and its Liquid Glass, as in Apple Music. The lens there really bends
    /// what is under it and moves at the system's own speed. The mini player rides on the bar, as in Apple Music:
    /// scrolling down folds the bar into a circle with the current tab, the player in the middle and search on
    /// the right; scrolling up unfolds it.
    @available(iOS 26.1, *)
    private var systemTabs: some View {
        TabView(selection: Binding(get: { tab }, set: { Haptics.tap(); select($0) })) {
            ForEach(tabs) { t in
                // Icons only, as asked; the title stays for VoiceOver.
                if t.id == searchTab {
                    SwiftUI.Tab(value: t.id, role: .search) { stack(t.id) } label: { Image(t.icon).accessibilityLabel(t.title) }
                } else {
                    SwiftUI.Tab(value: t.id) { stack(t.id) } label: {
                        if t.id == 0 { WaveTabIcon().accessibilityLabel(t.title) } else { Image(t.icon).accessibilityLabel(t.title) }
                    }
                }
            }
        }
        // Folding only makes sense with the player on the bar.
        .tabBarMinimizeBehavior(app.player.current != nil ? .onScrollDown : .never)
        .tabViewBottomAccessory(isEnabled: app.player.current != nil && !barsHidden) {
            AccessoryPlayer(hidden: playerShown, frame: frames.mini, coverFrame: frames.cover) { openPlayer() }
        }
    }

    private func stack(_ i: Int) -> some View {
        let hide = paths[i].contains { $0 == .settings || $0 == .equalizer }
        return NavigationStack(path: $paths[i]) {
            root(i)
                .toolbar(hide ? .hidden : .visible, for: .tabBar)
                .navigationDestination(for: Route.self) {
                    RouteView(route: $0).toolbar(hide ? .hidden : .visible, for: .tabBar)
                }
        }
        .environment(\.navigate) { paths[i].append($0) }
    }

    private func openDownloads() {
        tab = 2
        if paths[2].last != .downloads { paths[2] = [.downloads] }
    }

    private func select(_ i: Int) {
        // The search field of the tab left behind must not keep the keyboard up.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        if i == tab { withAnimation { paths[i] = [] } } else { tab = i }
    }

    /// Before iOS 26.1: our own glass tabs.
    private var ownTabs: some View {
        ZStack {
                ForEach(tabs) { t in
                    stack(t.id)
                    .opacity(tab == t.id ? 1 : 0)
                    .scaleEffect(tab == t.id ? 1 : 0.985)
                    .allowsHitTesting(tab == t.id)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // Floating glass: the lists scroll on under the mini player and the tabs.
                if !barsHidden {
                    VStack(spacing: 8) {
                        MiniPlayer(hidden: playerShown, frame: frames.mini, coverFrame: frames.cover) { openPlayer() }
                        TabBar(selected: tab) { i in
                            if i == tab { select(i) } else { withAnimation(.easeInOut(duration: 0.18)) { select(i) } }
                        }
                    }
                    .padding(.horizontal, 16).padding(.bottom, 2)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.32, dampingFraction: 0.9), value: barsHidden)
    }

    private static let grow = Animation.spring(response: 0.36, dampingFraction: 0.86)
    private static let shrink = Animation.spring(response: 0.34, dampingFraction: 0.9)

    private func openPlayer() {
        guard !playerShown, app.player.current != nil else { return }
        playerDrag = 0
        playerShown = true
        // A moment for the full player to lay out and say where its cover is.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 20_000_000)
            hero = coverFrame != nil
            withAnimation(Self.grow) { playerOpen = true } completion: { hero = false }
        }
    }

    private func closePlayer() {
        guard playerOpen else { return }
        hero = coverFrame != nil
        withAnimation(Self.shrink) { playerOpen = false; playerDrag = 0 } completion: {
            guard !playerOpen else { return }
            playerShown = false; hero = false; coverFrame = nil
        }
    }

    @ViewBuilder private func root(_ i: Int) -> some View {
        switch i {
        case 0: WaveScreen()
        case 1: HomeScreen()
        case 2: CollectionScreen()
        default: SearchScreen()
        }
    }
}

/// The tabs as in Apple Music on iOS 26. A touch lifts the yellow pill into a large clear lens that sticks
/// out of the bar while the bar swells a little; the lens follows the finger with a bit of inertia, stretches
/// with speed, squashes against the ends of the capsule and magnifies (and tints) exactly what is under it. On release it
/// flies to the nearest tab and shrinks back into the pill. A tap runs the same lens from the old tab to the new one.
private struct TabBar: View {
    let selected: Int
    let onSelect: (Int) -> Void
    @State private var lens = false
    @State private var pressed = false
    @State private var dragging = false
    /// The lens centre in the bar, while the lens is up.
    @State private var lensX: CGFloat = 0
    @State private var stretch: CGFloat = 1
    /// Bumped by every new touch, so the settling steps of an older one stop.
    @State private var gen = 0

    private static let fly = Animation.spring(response: 0.32, dampingFraction: 0.74)
    private static let follow = Animation.interactiveSpring(response: 0.2, dampingFraction: 0.8)

    var body: some View {
        GeometryReader { g in
            let W = g.size.width, H = g.size.height, w = W / CGFloat(tabs.count)
            let slot = { (i: Int) in w * (CGFloat(i) + 0.5) }
            // The lens in bar coordinates. It never leaves the capsule: pushed into an end it squashes
            // against it (narrower and a little taller), its outer edge pinned to the capsule's edge.
            let f = lens ? Self.squash(x: lensX, width: (w + 6) * stretch, height: H + 14, lo: -3, hi: W + 3)
                         : (x: slot(selected), width: w * stretch, height: H)
            let x = f.x, lw = f.width, lh = f.height
            // The icons under the lens are magnified and tinted only inside it.
            let lensShape = Capsule().frame(width: lw, height: lh).position(x: x, y: H / 2)
            ZStack {
                Capsule().fill(Theme.accent)
                    .frame(width: lw, height: lh).position(x: x, y: H / 2)
                    .opacity(lens ? 0 : 1)
                icons { id in !lens && id == selected ? .black : Color(white: 0.75) }
                    .mask { ZStack { Rectangle(); lensShape.opacity(lens ? 1 : 0).blendMode(.destinationOut) }.compositingGroup() }
                Lens(highlight: CGSize(width: stretch > 1 ? (stretch - 1) * 60 : 0, height: 0))
                    .frame(width: lw, height: lh).position(x: x, y: H / 2)
                    .opacity(lens ? 1 : 0)
                icons { _ in Theme.accent }
                    .scaleEffect(1.2, anchor: UnitPoint(x: W > 0 ? x / W : 0.5, y: 0.5))
                    .mask { lensShape }
                    .opacity(lens ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .contentShape(Capsule())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    if !pressed {
                        gen += 1
                        if !lens { var t = Transaction(); t.disablesAnimations = true; withTransaction(t) { lensX = slot(selected) } }
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.78)) { pressed = true; lens = true }
                    }
                    if !dragging && abs(v.translation.width) > 6 { dragging = true }
                    guard dragging else { return }
                    withAnimation(Self.follow) {
                        lensX = min(W + w * 0.6, max(-w * 0.6, v.location.x))
                        stretch = 1 + min(0.22, abs(v.velocity.width) / 2600)
                    }
                }
                .onEnded { v in
                    let endX = v.location.x
                    let i = min(tabs.count - 1, max(0, Int(endX / w)))
                    let tap = !dragging && i != selected
                    dragging = false
                    let g = gen
                    Haptics.tap()
                    onSelect(i)
                    // As in Apple Music: a quick hop to the tab, and the lens starts to shrink back while still landing.
                    if tap {
                        withAnimation(.easeOut(duration: 0.1)) { stretch = 1.14 } completion: {
                            guard g == gen else { return }
                            withAnimation(.spring(response: 0.22, dampingFraction: 0.72)) { stretch = 1 }
                        }
                    } else {
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.78)) { stretch = 1 }
                    }
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) { lensX = slot(i); pressed = false }
                    DispatchQueue.main.asyncAfter(deadline: .now() + (tap ? 0.16 : 0.12)) {
                        guard g == gen else { return }
                        withAnimation(.spring(response: 0.2, dampingFraction: 0.9)) { lens = false }
                    }
                })
        }
        .frame(height: 48)
        .padding(5)
        .glassSurface(Capsule(), highlight: CGSize(width: lens ? lensX - 40 : 0, height: 0))
        .scaleEffect(pressed ? 1.04 : 1)
    }

    private func icons(_ color: @escaping (Int) -> Color) -> some View {
        HStack(spacing: 0) {
            ForEach(tabs) { t in
                Group {
                    if t.id == 0 { WaveTabIcon() } else { Image(t.icon).renderingMode(.template).resizable().scaledToFit() }
                }
                    .frame(width: 24, height: 24)
                    .foregroundStyle(color(t.id))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityElement()
                    .accessibilityLabel(t.title)
                    .accessibilityAddTraits(selected == t.id ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { onSelect(t.id) }
            }
        }
    }

    /// Keeps a lens centred at `x` inside `lo...hi`. Where it would stick out, the outer edge stays on the bound
    /// and the lens gets narrower by how far the finger pushes on (down to 60%), bulging up and down a little.
    static func squash(x: CGFloat, width: CGFloat, height: CGFloat, lo: CGFloat, hi: CGFloat) -> (x: CGFloat, width: CGFloat, height: CGFloat) {
        let over = max(lo - (x - width / 2), (x + width / 2) - hi, 0)
        guard over > 0 else { return (x, width, height) }
        let w = max(width * 0.6, width - over * 0.85)
        let squeeze = 1 - w / width
        return (x < (lo + hi) / 2 ? lo + w / 2 : hi - w / 2, w, height * (1 + squeeze * 0.2))
    }
}

/// A clear, magnifying-glass look: the bar shows through, only a bright rim, a soft lensing highlight and a shadow.
private struct Lens: View {
    var highlight: CGSize = .zero
    private let rim = LinearGradient(colors: [.white.opacity(0.75), .white.opacity(0.1), .white.opacity(0.5)], startPoint: .topLeading, endPoint: .bottomTrailing)
    var body: some View {
        Capsule().fill(LinearGradient(colors: [.white.opacity(0.12), .white.opacity(0.03)], startPoint: .top, endPoint: .bottom))
            .overlay(Capsule().strokeBorder(rim, lineWidth: 1.2))
            .overlay(Capsule().inset(by: 3).strokeBorder(.white.opacity(0.08), lineWidth: 2).blur(radius: 1.5))
            .overlay(GlassHighlight(shape: Capsule(), offset: highlight, strength: 0.35))
            .compositingGroup()
            .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
    }
}

/// The soft "lensing" cue of Liquid Glass: a radial white highlight in soft-light, shifted by the finger.
private struct GlassHighlight<S: Shape>: View {
    let shape: S
    var offset: CGSize = .zero
    var strength: Double = 0.16
    var body: some View {
        // Only the gradient's centre moves, so the highlight has no hard edge inside the shape.
        GeometryReader { g in
            RadialGradient(colors: [.white.opacity(strength), .clear],
                           center: UnitPoint(x: 0.12 + (g.size.width > 0 ? offset.width / g.size.width : 0), y: 0.05),
                           startRadius: 0, endRadius: max(g.size.width * 0.55, 60))
        }
        .clipShape(shape)
        .blendMode(.softLight)
            .allowsHitTesting(false)
    }
}

extension View {
    /// The floating glass of the tabs and the mini player: a thin blurred material, a hairline white rim,
    /// a soft highlight that slides with the finger and a deep soft shadow, so the surface floats over the list.
    func glassSurface<S: Shape>(_ shape: S, highlight: CGSize = .zero) -> some View {
        background {
            shape.fill(.ultraThinMaterial)
                .overlay(shape.fill(LinearGradient(colors: [.white.opacity(0.07), .clear, .black.opacity(0.08)], startPoint: .top, endPoint: .bottom)))
        }
        .overlay(shape.stroke(LinearGradient(colors: [.white.opacity(0.32), .white.opacity(0.1), .white.opacity(0.2)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
        .overlay(GlassHighlight(shape: shape, offset: highlight))
        .compositingGroup()
        .shadow(color: .black.opacity(0.22), radius: 18, y: 10)
    }

    /// Liquid Glass on iOS 26 and later; a blurred material before that.
    @ViewBuilder func glass<S: Shape>(_ shape: S, interactive: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(.white.opacity(0.14), lineWidth: 0.5))
        }
    }
}
