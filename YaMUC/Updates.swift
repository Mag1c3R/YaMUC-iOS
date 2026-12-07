import Foundation
import Observation

/// New versions: the GitHub releases of YaMUC that carry an .ipa. iOS lets no app replace itself,
/// so YaMUC shows what is new and a link to the file; AltStore or SideStore installs it over this one.
@MainActor @Observable
final class Updates {
    struct Release: Equatable { let version: String; let notes: String; let file: URL; let page: URL }

    static let repo = "Mag1c3R/YaMUC-iOS"
    private(set) var available: Release?
    private(set) var checking = false
    private let defaults = UserDefaults.standard

    var current: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    /// On start at most every 6 hours; from settings at once. A banner closed for a version stays closed.
    func check(manual: Bool = false) async -> String? {
        let now = Date().timeIntervalSince1970
        if !manual && now - defaults.double(forKey: "updatesCheckedAt") < 6 * 3600 { return nil }
        defaults.set(now, forKey: "updatesCheckedAt")
        checking = true
        defer { checking = false }
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases?per_page=15")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 15
        guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
              let list = (try? JSONSerialization.jsonObject(with: data)) as? [JSON] else { return "Не удалось проверить обновления" }
        for r in list where !r.bool("draft") && !r.bool("prerelease") {
            guard let asset = r.objects("assets").first(where: { $0.string("name").lowercased().hasSuffix(".ipa") }),
                  let file = URL(string: asset.string("browser_download_url")), let page = URL(string: r.string("html_url")) else { continue }
            let version = r.string("tag_name").trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            guard Self.newer(version, than: current) else { break }
            let rel = Release(version: version, notes: r.string("body"), file: file, page: page)
            if manual || defaults.string(forKey: "updateDismissed") != version { available = rel }
            return nil
        }
        return manual ? "Установлена последняя версия \(current)" : nil
    }

    func dismiss() {
        if let v = available?.version { defaults.set(v, forKey: "updateDismissed") }
        available = nil
    }

    static func newer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }
}
