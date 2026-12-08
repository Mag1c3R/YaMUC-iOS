import SwiftUI
import WebKit

struct SettingsScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openLogin) private var openLogin
    @Environment(\.openURL) private var openURL
    @Environment(\.navigate) private var navigate
    @State private var licenses = false
    @State private var sizes = (downloads: Int64(0), cache: Int64(0))
    @State private var updateNote: String?

    var body: some View {
        @Bindable var model = app
        let mod = app.restore.state
        List {
            Section("Аккаунт") {
                if let a = app.account {
                    Line(title: a.name.isEmpty ? a.login : a.name,
                         subtitle: a.hasPlus ? "Плюс активен — треки целиком" : "Без Плюса треки Яндекса играют 30 секунд",
                         action: "Выйти") { app.signOut() }
                } else {
                    Line(title: "Не выполнен вход", subtitle: "Треки Яндекса играют 30 секунд", action: "Войти", onAction: openLogin)
                }
            }
            Section("Антицензура") {
                Toggle(isOn: Binding(get: { mod.enabled }, set: { on in Task { await app.restore.setEnabled(on) } })) {
                    Text2(title: "Антицензура", subtitle: "Заблокированные треки играют, не серые, с полными названиями; вырезанные треки на своих местах")
                }
                Toggle(isOn: Binding(get: { mod.externalAllowed }, set: { on in Task { await app.restore.setExternalAllowed(on) } })) {
                    Text2(title: "Внешние источники", subtitle: "Брать аудио заблокированных треков из сторонних баз (FckCensorData, FkCensorData), а не только из своей")
                }
                .disabled(!mod.enabled)
                Line(title: "База", subtitle: !mod.loaded ? "Загрузка…" : mod.error.isEmpty ? tracksWord(mod.count) : mod.error, action: "Обновить") { app.restore.refresh(force: true) }
                if let f = app.restore.failure {
                    Text("Не удалось включить без цензуры: \(f.title) (\(f.reason)). Если трек всё же заиграл, это версия Яндекса. Проверьте интернет и включите трек ещё раз.")
                        .font(.footnote).foregroundStyle(.red)
                }
            }
            Section {
                // The row says only which quality; what it means (the bitrate) is on the screen where it is chosen.
                NavigationLink(value: Route.quality(download: false)) { LabeledContent("При прослушивании", value: model.quality.title) }
                NavigationLink(value: Route.quality(download: true)) { LabeledContent("При скачивании", value: model.downloadQuality.title) }
                NavigationLink(value: Route.equalizer) { Text2(title: "Эквалайзер", subtitle: app.equalizer.title) }
                // Only the name here; what each kind does is told where it is chosen.
                NavigationLink(value: Route.transition) { LabeledContent("Переход между треками", value: app.player.transition.title) }
            } header: { Text("Звук") } footer: {
                Text("Полные треки Яндекса — с Плюсом. Восстановленные треки играют в качестве из базы.")
            }
            Section("Хранилище") {
                Line(title: "Скачанные", subtitle: "\(tracksWord(app.store.downloads.count)) · \(formatSize(sizes.downloads))", action: "Открыть") { navigate(.downloads) }
                Line(title: "Кэш", subtitle: "\(formatSize(sizes.cache)) · недавно прослушанные треки, до 1 ГБ", action: "Очистить") {
                    app.store.clearCache(); sizes.cache = app.store.cacheSize
                }
            }
            Section("О приложении") {
                Line(title: "Создатель", subtitle: "Mag1c3R")
                Line(title: "Обратная связь", subtitle: "Telegram @Mag1c3R", action: "Написать") { openURL(URL(string: "https://t.me/Mag1c3R")!) }
                Line(title: "Версия \(app.updates.current)", subtitle: updateNote ?? "Новые версии — в GitHub-релизах YaMUC",
                     action: app.updates.checking ? "…" : "Проверить") { Task { updateNote = await app.updates.check(manual: true) } }
                Line(title: "Что нового", subtitle: "Изменения по версиям", action: "Открыть") { navigate(.whatsNew) }
                Line(title: "Лицензии открытого кода", subtitle: "Уведомления сторонних компонентов", action: "Показать") { licenses = true }
            }
            Section { Text("Не связан с Яндексом.").font(.footnote).foregroundStyle(Theme.muted) }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .task { sizes = (app.store.downloadsSize, app.store.cacheSize) }
        .navigationTitle("Настройки")
        .navigationBarTitleDisplayMode(.inline)
        .tint(Theme.accent)
        .alert("Лицензии открытого кода", isPresented: $licenses) {
            Button("Закрыть", role: .cancel) {}
        } message: {
            Text("Восстановление треков основано на FckCensor — Copyright (c) Hazzz895, лицензия MIT.\n\nБаза антицензуры собрана на основе FckCensorData (Hazzz895) и FkCensorData (fcensor-data).\n\nТексты песен для треков из базы — LRCLIB (lrclib.net).")
        }
    }
}

private struct Text2: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(subtitle).font(.footnote).foregroundStyle(Theme.muted)
        }
    }
}

private struct Line: View {
    let title: String
    let subtitle: String
    var action: String?
    var onAction: () -> Void = {}
    var body: some View {
        HStack {
            Text2(title: title, subtitle: subtitle)
            Spacer()
            if let action { Button(action, action: onAction).foregroundStyle(Theme.accent).buttonStyle(.borderless) }
        }
    }
}

// MARK: Login
struct LoginView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var loading = true
    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                LoginWeb(loading: $loading) { token in app.signedIn(token: token); dismiss() }
                if loading { ProgressView().progressViewStyle(.linear).tint(Theme.accent) }
            }
            .navigationTitle("Вход через Яндекс ID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() }.tint(Theme.accent) } }
        }
    }
}

/// Yandex's own sign-in page; only the token from its final redirect is kept.
private struct LoginWeb: UIViewRepresentable {
    @Binding var loading: Bool
    let onToken: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let v = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        v.navigationDelegate = context.coordinator
        context.coordinator.urlWatch = v.observe(\.url, options: [.new]) { [weak coord = context.coordinator] w, _ in
            if let u = w.url { DispatchQueue.main.async { coord?.check(u) } }
        }
        v.load(URLRequest(url: Auth.loginURL))
        return v
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let parent: LoginWeb
        var urlWatch: NSKeyValueObservation?
        private var done = false
        init(_ p: LoginWeb) { parent = p }

        @discardableResult func check(_ url: URL) -> Bool {
            guard let t = Auth.token(from: url) else { return false }
            if !done { done = true; parent.onToken(t) }
            return true
        }

        func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let u = action.request.url, check(u) { decisionHandler(.cancel); return }
            decisionHandler(.allow)
        }
        func webView(_ w: WKWebView, didStartProvisionalNavigation n: WKNavigation!) { parent.loading = true }
        func webView(_ w: WKWebView, didFinish n: WKNavigation!) { parent.loading = false }
        func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { parent.loading = false }
    }
}

/// Choosing the quality for listening or for downloads; here each option says what it means.
struct QualityScreen: View {
    @Environment(AppModel.self) private var app
    let download: Bool
    var body: some View {
        @Bindable var model = app
        let selection = download ? $model.downloadQuality : $model.quality
        List {
            ForEach(Quality.allCases) { q in
                Button { if selection.wrappedValue != q { Haptics.select() }; selection.wrappedValue = q } label: {
                    HStack {
                        Text2(title: q.title, subtitle: q.subtitle)
                        Spacer()
                        if selection.wrappedValue == q { Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Theme.accent) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle(download ? "При скачивании" : "При прослушивании")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The kinds of transition between tracks, each with what it does.
struct TransitionScreen: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        List {
            ForEach(Transition.allCases) { t in
                Button { if app.player.transition != t { Haptics.select() }; app.player.transition = t } label: {
                    HStack {
                        Text2(title: t.title, subtitle: t.subtitle)
                        Spacer()
                        if app.player.transition == t { Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Theme.accent) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Переход между треками")
        .navigationBarTitleDisplayMode(.inline)
    }
}
