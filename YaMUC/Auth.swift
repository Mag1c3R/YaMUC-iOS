import Foundation
import Security
import WebKit

/// The Yandex ID session. The user signs in on Yandex's own page (oauth.yandex.ru) inside the app;
/// the app keeps only the access token Yandex hands back (in the Keychain), never the password.
final class Auth {
    static let loginURL = URL(string: "https://oauth.yandex.ru/authorize?response_type=token&client_id=23cabbbdc6cd418abb4b39c32c41195d")!
    private let service = "io.github.mag1c3r.ymuc.token"
    private(set) var token: String?

    init() { token = read() }

    var account: Account? {
        get { UserDefaults.standard.data(forKey: "account").flatMap { try? JSONDecoder().decode(Account.self, from: $0) } }
        set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "account") }
    }

    func save(token t: String) {
        token = t
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(q as CFDictionary)
        var add = q
        add[kSecValueData as String] = Data(t.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        #if targetEnvironment(simulator)
        // Unsigned simulator builds have no Keychain access; a real (signed) install always uses the Keychain.
        if status == errSecMissingEntitlement { UserDefaults.standard.set(t, forKey: "simulatorToken") }
        #endif
    }

    func signOut() {
        token = nil
        account = nil
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
        #if targetEnvironment(simulator)
        UserDefaults.standard.removeObject(forKey: "simulatorToken")
        #endif
        // The next sign-in starts clean on Yandex's page too.
        let store = WKWebsiteDataStore.default()
        store.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { records in
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: records.filter { $0.displayName.contains("yandex") }) {}
        }
    }

    private func read() -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else {
            #if targetEnvironment(simulator)
            return UserDefaults.standard.string(forKey: "simulatorToken")
            #else
            return nil
            #endif
        }
        return String(data: d, encoding: .utf8)
    }

    /// Yandex ID implicit flow: Yandex redirects back with #access_token=…
    static func token(from url: URL) -> String? {
        let s = url.absoluteString
        guard let r = s.range(of: "[#&?]access_token=[^&]+", options: .regularExpression) else { return nil }
        let t = s[r].split(separator: "=", maxSplits: 1).last.map(String.init) ?? ""
        return (10...400).contains(t.count) ? t : nil
    }
}
