import SwiftUI

/// One version from CHANGELOG.md: its intro text and its list of changes.
private struct ChangelogRelease: Identifiable {
    let version: String
    var intro: [String] = []
    var items: [String] = []
    var id: String { version }
}

private func parseChangelog(_ text: String) -> [ChangelogRelease] {
    var out: [ChangelogRelease] = []
    var current: ChangelogRelease?
    for raw in text.components(separatedBy: .newlines) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("## ") {
            if let c = current { out.append(c) }
            current = ChangelogRelease(version: String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces))
        } else if current == nil || line.isEmpty {
            continue
        } else if line.hasPrefix("- ") {
            current?.items.append(String(line.dropFirst(2)))
        } else {
            current?.intro.append(line)
        }
    }
    if let c = current { out.append(c) }
    return out
}

/// Compares dotted versions: 0.1.10 is newer than 0.1.9.
private func compareVersions(_ a: String, _ b: String) -> Int {
    let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
    for i in 0..<max(x.count, y.count) {
        let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
        if l != r { return l < r ? -1 : 1 }
    }
    return 0
}

/// Settings → «Что нового»: every version's changes, the installed one opened and marked.
struct WhatsNewScreen: View {
    @Environment(AppModel.self) private var app
    private let releases: [ChangelogRelease] = {
        guard let url = Bundle.main.url(forResource: "CHANGELOG", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return parseChangelog(text)
    }()

    var body: some View {
        ScrollView {
            if releases.isEmpty {
                Text("Список изменений не найден").foregroundStyle(Theme.muted).padding(20)
            }
            LazyVStack(spacing: 10) {
                ForEach(Array(releases.enumerated()), id: \.element.id) { i, r in
                    let cmp = compareVersions(r.version, app.updates.current)
                    ChangelogCard(release: r, installed: cmp == 0, upcoming: cmp > 0, startOpen: cmp >= 0 || i == 0)
                }
            }
            .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 24)
        }
        .background(Theme.background)
        .navigationTitle("Что нового")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ChangelogCard: View {
    let release: ChangelogRelease
    let installed: Bool
    let upcoming: Bool
    @State private var open: Bool

    init(release: ChangelogRelease, installed: Bool, upcoming: Bool, startOpen: Bool) {
        self.release = release
        self.installed = installed
        self.upcoming = upcoming
        _open = State(initialValue: startOpen)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        Button { withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { open.toggle() } } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Text("Версия \(release.version)").font(.title3.bold())
                    if installed { VersionBadge(text: "У вас", background: Theme.accent, foreground: .black) }
                    else if upcoming { VersionBadge(text: "Скоро", background: .white.opacity(0.14), foreground: .white) }
                    Spacer()
                    Text("\(release.items.count)").font(.footnote).foregroundStyle(.white.opacity(0.45))
                    Image(systemName: "chevron.down").font(.subheadline.weight(.semibold)).foregroundStyle(.white.opacity(0.6))
                        .rotationEffect(.degrees(open ? 180 : 0))
                }
                if open {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(release.intro, id: \.self) { Text($0).foregroundStyle(.white.opacity(0.85)) }
                        ForEach(release.items, id: \.self) { item in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Circle().fill(Theme.accent).frame(width: 6, height: 6).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                                Text(item).foregroundStyle(.white.opacity(0.85)).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .font(.subheadline)
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(installed ? Theme.accent.opacity(0.08) : Color(white: 0.1), in: shape)
            .overlay { if installed { shape.strokeBorder(Theme.accent.opacity(0.45), lineWidth: 1) } }
            .clipShape(shape)
            .contentShape(shape)
        }
        .buttonStyle(PressStyle(scale: 0.98))
        .foregroundStyle(.white)
    }
}

private struct VersionBadge: View {
    let text: String
    let background: Color
    let foreground: Color
    var body: some View {
        Text(text).font(.caption2.bold()).foregroundStyle(foreground)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(background, in: Capsule())
    }
}
