import UIKit
import WebKit

/// The website as an app. Everything about teams, matches and scoring lives there; Go live opens the camera of this app.
final class HomeController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private var web: WKWebView!
    private let offline = UIStackView()
    private var asked = false

    static func makeWeb() -> WKWebView {
        let c = WKWebViewConfiguration()
        c.allowsInlineMediaPlayback = true
        c.mediaTypesRequiringUserActionForPlayback = []
        // the website keeps an app signed in for 30 days
        let js = "if(location.hostname.indexOf('mhcricket')>=0)document.cookie='mhapp=1;path=/;max-age=31536000;samesite=lax'"
        c.userContentController.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let w = WKWebView(frame: .zero, configuration: c)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.scrollView.backgroundColor = .clear
        return w
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.03, green: 0.10, blue: 0.08, alpha: 1)
        web = HomeController.makeWeb()
        web.navigationDelegate = self
        web.uiDelegate = self
        web.configuration.userContentController.add(self, name: "app")
        web.allowsBackForwardNavigationGestures = true
        web.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(web)
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: g.topAnchor), web.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            web.leadingAnchor.constraint(equalTo: g.leadingAnchor), web.trailingAnchor.constraint(equalTo: g.trailingAnchor)
        ])
        let t = UILabel()
        t.text = "No internet"
        t.textColor = .white
        t.font = .boldSystemFont(ofSize: 22)
        let b = UIButton(type: .system)
        b.setTitle("Try again", for: .normal)
        b.titleLabel?.font = .boldSystemFont(ofSize: 18)
        b.addTarget(self, action: #selector(loadHome), for: .touchUpInside)
        offline.axis = .vertical
        offline.spacing = 14
        offline.alignment = .center
        offline.addArrangedSubview(t)
        offline.addArrangedSubview(b)
        offline.isHidden = true
        offline.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(offline)
        NSLayoutConstraint.activate([offline.centerXAnchor.constraint(equalTo: view.centerXAnchor), offline.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
        loadHome()
    }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    @objc private func loadHome() {
        offline.isHidden = true
        web.isHidden = false
        web.load(URLRequest(url: URL(string: homeAddress + "/panel.php")!))
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-ask") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 40) { [weak self] in
                self?.web.evaluateJavaScript("window.fetch=function(){return Promise.resolve({text:function(){return Promise.resolve('{\"code\":\"demo\"}')}})};location.href='panel.php?p=iphone';0", completionHandler: nil)
            }
        }
        #endif
    }

    private func outside(_ u: URL) { UIApplication.shared.open(u, options: [:], completionHandler: nil) }
    private func isCamera(_ u: URL) -> Bool {
        guard let h = u.host, h.contains("mhcricket") else { return false }
        let q = u.query ?? ""
        return u.path.hasSuffix("/panel.php") && q.contains("p=iphone") || u.path.hasSuffix("/screen.php") && q.contains("phone=1")
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let u = action.request.url else { return .allow }
        if isCamera(u) { goLive(); return .cancel }
        if let s = u.scheme, !["http", "https", "about", "blob", "data"].contains(s) { outside(u); return .cancel }
        if action.targetFrame?.isMainFrame == true, let h = u.host, !h.contains("mhcricket") { outside(u); return .cancel }
        return .allow
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let u = action.request.url else { return nil }
        if isCamera(u) { goLive() } else if let h = u.host, h.contains("mhcricket") { webView.load(action.request) } else { outside(u) }
        return nil
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let c = (error as NSError).code
        if c == NSURLErrorCancelled || c == 102 { return }
        web.isHidden = true
        offline.isHidden = false
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
            let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "OK", style: .default) { _ in k.resume() })
            (presentedViewController ?? self).present(a, animated: true)
        }
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await withCheckedContinuation { (k: CheckedContinuation<Bool, Never>) in
            let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in k.resume(returning: false) })
            a.addAction(UIAlertAction(title: "OK", style: .default) { _ in k.resume(returning: true) })
            (presentedViewController ?? self).present(a, animated: true)
        }
    }

    /// Asks the website which match is on air and which stream keys are saved, then opens the camera.
    private func goLive() {
        guard !asked, presentedViewController == nil else { return }
        asked = true
        let js = "fetch('api/app.php',{cache:'no-store'}).then(function(r){return r.text()}).catch(function(){return '{}'}).then(function(t){window.webkit.messageHandlers.app.postMessage(t)});0"
        web.evaluateJavaScript(js, completionHandler: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in self?.asked = false }
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard asked, message.frameInfo.securityOrigin.host.contains("mhcricket") else { return }
        asked = false
        var j: [String: Any] = [:]
        if let t = message.body as? String, let d = t.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { j = o }
        guard let code = j["code"] as? String, !code.isEmpty else {
            let a = UIAlertController(title: "Sign in first", message: nil, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "OK", style: .default))
            present(a, animated: true)
            return
        }
        let l = LiveController(code: code, keys: j["keys"] as? [String: String] ?? [:])
        l.modalPresentationStyle = .fullScreen
        present(l, animated: true)
    }
}
