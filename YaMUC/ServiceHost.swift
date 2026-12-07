import Foundation
import WebKit
import SwiftUI

/// Runs the shared mod's catalogue service (Service/service.js, built from Yandex-Music-UnCensored-Core
/// for YaMUC) in a hidden WKWebView — the same service as the desktop app, the Android app and YaMUC
/// for Android. Requests: catalog, search, sources, status, refresh, toggle.
@MainActor
final class ServiceHost: NSObject {
    static let scheme = "ymuc-app"
    private static let yandex = try! NSRegularExpression(pattern: #"^https://api\.music\.yandex\.net/(?:tracks\?track-ids=[0-9]{1,20}(?:,[0-9]{1,20}){0,99}|albums/[0-9]{1,20}/with-tracks)$"#)

    let view: WKWebView
    private let dir: URL
    private var pending: [Int: CheckedContinuation<JSON?, Error>] = [:]
    private var queue: [() -> Void] = []
    private var seq = 0
    private var ready = false
    var onChanged: (() -> Void)?

    override init() {
        dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ymuc", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let assets = Assets()
        config.setURLSchemeHandler(assets, forURLScheme: ServiceHost.scheme)
        let content = WKUserContentController()
        content.addUserScript(WKUserScript(source: ServiceHost.prelude, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController = content
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        super.init()
        let proxy = Proxy(self)
        content.add(proxy, name: "ymuc")
        content.addScriptMessageHandler(proxy, contentWorld: .page, name: "ymucReply")
        view.uiDelegate = self
        view.isUserInteractionEnabled = false
        view.alpha = 0.01
        view.load(URLRequest(url: URL(string: "\(ServiceHost.scheme)://app/index.html")!))
    }

    /// op is message | get | set.
    func request(_ op: String, _ arg: JSON) async throws -> JSON? {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<JSON?, Error>) in
            let run = { [weak self] in
                guard let self else { return }
                self.seq += 1
                let id = self.seq
                self.pending[id] = c
                let argJson = String(data: (try? JSONSerialization.data(withJSONObject: arg)) ?? Data("{}".utf8), encoding: .utf8) ?? "{}"
                self.view.evaluateJavaScript("ymucHandle(\(id),\(ServiceHost.quote(op)),\(ServiceHost.quote(argJson)))", completionHandler: nil)
            }
            if ready { run() } else { queue.append(run) }
        }
    }

    func message(_ msg: JSON) async throws -> JSON? { try await request("message", msg) }

    fileprivate func received(_ body: Any) {
        guard let m = body as? JSON else { return }
        switch m.string("op") {
        case "ready":
            ready = true
            let q = queue; queue.removeAll(); q.forEach { $0() }
        case "reply":
            guard let c = pending.removeValue(forKey: m.int("id")) else { return }
            let error = m.string("error")
            if !error.isEmpty { c.resume(throwing: ApiError(message: error)); return }
            let value = m.string("value")
            c.resume(returning: (try? JSONSerialization.jsonObject(with: Data(value.utf8))) as? JSON)
        case "changed": onChanged?()
        default: break
        }
    }

    /// Yandex refuses its API to pages from other origins, so the service's requests for the third
    /// source's titles and album places are made here, natively, without that Origin. Only the
    /// fixed unauthenticated GETs the service may make.
    fileprivate func yandexFetch(_ url: String) async -> JSON {
        guard ServiceHost.yandex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil, let u = URL(string: url) else { return ["status": 403, "body": ""] }
        var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await URLSession.shared.data(for: r) else { return ["status": 502, "body": ""] }
        return ["status": (resp as? HTTPURLResponse)?.statusCode ?? 502, "body": String(data: data, encoding: .utf8) ?? ""]
    }

    private func file(_ name: String?) -> URL? {
        guard let n = name, n.range(of: "^[A-Za-z0-9._-]{1,80}$", options: .regularExpression) != nil else { return nil }
        return dir.appendingPathComponent(n)
    }

    /// The service's synchronous file calls arrive as prompt() (the only synchronous bridge WKWebView has).
    fileprivate func sync(_ op: String, _ a: JSON) -> String? {
        let fm = FileManager.default
        switch op {
        case "readFile": return file(a.str("name")).flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        case "writeFile":
            guard let f = file(a.str("name")) else { return "0" }
            return (try? a.string("data").write(to: f, atomically: true, encoding: .utf8)) != nil ? "1" : "0"
        case "renameFile":
            guard let from = file(a.str("from")), let to = file(a.str("to")) else { return "0" }
            try? fm.removeItem(at: to)
            return (try? fm.moveItem(at: from, to: to)) != nil ? "1" : "0"
        case "deleteFile":
            guard let f = file(a.str("name")) else { return "0" }
            return (try? fm.removeItem(at: f)) != nil ? "1" : "0"
        default: return nil
        }
    }

    private static func quote(_ s: String) -> String {
        let d = try! JSONSerialization.data(withJSONObject: [s])
        let a = String(data: d, encoding: .utf8)!
        return String(a.dropFirst().dropLast())
    }

    private static let prelude = #"""
    (()=>{
    const post=m=>window.webkit.messageHandlers.ymuc.postMessage(m);
    const sync=(op,arg)=>prompt('ymuc:'+op,JSON.stringify(arg));
    window.YMUCHost={
      ready(){post({op:'ready'})},
      reply(id,value,error){post({op:'reply',id,value:value==null?'null':String(value),error:error||''})},
      changed(json){post({op:'changed'})},
      readFile(name){const r=sync('readFile',{name});return r==null?null:r},
      writeFile(name,data){return sync('writeFile',{name,data:String(data)})==='1'},
      renameFile(from,to){return sync('renameFile',{from,to})==='1'},
      deleteFile(name){return sync('deleteFile',{name})==='1'}
    };
    const Y=/^https:\/\/api\.music\.yandex\.net\/(?:tracks\?track-ids=[0-9]{1,20}(?:,[0-9]{1,20}){0,99}|albums\/[0-9]{1,20}\/with-tracks)$/;
    const nf=window.fetch.bind(window);
    window.fetch=async(input,opts)=>{
      const u=String(input&&input.url||input);
      if(!Y.test(u))return nf(input,opts);
      const r=await window.webkit.messageHandlers.ymucReply.postMessage({op:'yandex',url:u});
      const status=r&&r.status>=200&&r.status<=599?r.status:502;
      const resp=new Response(status===204||status===304?null:(r&&r.body)||'',{status,headers:{'Content-Type':'application/json'}});
      Object.defineProperty(resp,'url',{value:u});
      return resp;
    };
    })();
    """#
}

extension ServiceHost: WKUIDelegate {
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        guard prompt.hasPrefix("ymuc:"), frame.request.url?.scheme == ServiceHost.scheme else { completionHandler(nil); return }
        let arg = (try? JSONSerialization.jsonObject(with: Data((defaultText ?? "{}").utf8))) as? JSON ?? [:]
        completionHandler(sync(String(prompt.dropFirst(5)), arg))
    }
}

/// Keeps WebKit from retaining the host; only our own service page posts here.
private final class Proxy: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
    weak var host: ServiceHost?
    init(_ host: ServiceHost) { self.host = host }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.request.url?.scheme == ServiceHost.scheme else { return }
        MainActor.assumeIsolated { host?.received(message.body) }
    }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.frameInfo.request.url?.scheme == ServiceHost.scheme, let m = message.body as? JSON, m.string("op") == "yandex" else { replyHandler(nil, "denied"); return }
        let url = m.string("url")
        Task { @MainActor in
            guard let host else { replyHandler(nil, "gone"); return }
            replyHandler(await host.yandexFetch(url), nil)
        }
    }
}

/// Serves index.html and service.js from the app bundle on ymuc-app://app/.
private final class Assets: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let name = task.request.url?.lastPathComponent ?? ""
        let parts = name.split(separator: ".")
        guard parts.count == 2, ["index.html", "service.js"].contains(name),
              let url = Bundle.main.url(forResource: String(parts[0]), withExtension: String(parts[1])),
              let data = try? Data(contentsOf: url) else {
            task.didFailWithError(URLError(.fileDoesNotExist)); return
        }
        let type = name.hasSuffix(".js") ? "text/javascript" : "text/html"
        task.didReceive(HTTPURLResponse(url: task.request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                        headerFields: ["Content-Type": "\(type); charset=utf-8", "Content-Length": "\(data.count)"])!)
        task.didReceive(data)
        task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

/// Keeps the service's web view in the window, so iOS treats it as live and runs its timers.
struct ServiceHostView: UIViewRepresentable {
    let host: ServiceHost
    func makeUIView(context: Context) -> UIView {
        let v = UIView(frame: .zero)
        v.isUserInteractionEnabled = false
        v.addSubview(host.view)
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}
