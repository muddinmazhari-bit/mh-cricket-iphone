import AVFoundation
import UIKit
import WebKit

/// The camera screen: picture with graphics on the left, scoring on the right.
final class LiveController: UIViewController {
    private let code: String
    private var keys: [String: String]
    private let studio = Studio()
    private let stage = UIView(), bar = UIStackView(), status = UILabel(), note = UILabel()
    private var preview: AVCaptureVideoPreviewLayer!
    private var graphics: WKWebView!, scoring: WKWebView!
    private var liveB: UIButton!, recB: UIButton!, micB: UIButton!, fullB: UIButton!
    private var full = false, busy = false, zoomFrom: CGFloat = 1, zoomNow: CGFloat = 1, facebook = false
    private var snapTimer: Timer?, clock: Timer?, word = "", good = false
    private var task = UIBackgroundTaskIdentifier.invalid

    init(code: String, keys: [String: String]) {
        self.code = code
        self.keys = keys
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.03, green: 0.07, blue: 0.06, alpha: 1)
        stage.backgroundColor = .black
        stage.clipsToBounds = true
        view.addSubview(stage)
        preview = AVCaptureVideoPreviewLayer(session: studio.session)
        preview.videoGravity = .resizeAspectFill
        stage.layer.addSublayer(preview)

        // drawn at the size of the video and shown smaller, so that the letters stay sharp
        graphics = HomeController.makeWeb()
        graphics.frame = CGRect(x: 0, y: 0, width: Studio.width, height: Studio.height)
        graphics.isUserInteractionEnabled = false
        graphics.scrollView.contentInsetAdjustmentBehavior = .never
        stage.addSubview(graphics)
        graphics.load(URLRequest(url: URL(string: homeAddress + "/overlay.php?c=" + code)!))

        #if targetEnvironment(simulator)
        if code == "demo" {
            graphics.load(URLRequest(url: URL(string: homeAddress + "/overlay.php?demo=1&clean=1&preview=1")!))
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { self.studio.goLive(address: "rtmp://127.0.0.1:1935/live", key: "test"); self.record() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 32) { self.record() }
        }
        #endif

        scoring = HomeController.makeWeb()
        view.addSubview(scoring)
        scoring.load(URLRequest(url: URL(string: homeAddress + "/panel.php?p=score&dock=1")!))

        liveB = button("Go live", #selector(live))
        recB = button("Record", #selector(record))
        micB = button("Mic on", #selector(mic))
        fullB = button("Full view", #selector(toggleFull))
        bar.axis = .horizontal
        bar.spacing = 6
        bar.distribution = .fillProportionally
        for b in [button("Close", #selector(leave)), liveB!, recB!, micB!, button("Camera", #selector(flip)), fullB!] { bar.addArrangedSubview(b) }
        liveB.backgroundColor = UIColor(red: 0.83, green: 0.13, blue: 0.18, alpha: 1)
        view.addSubview(bar)

        for l in [status, note] {
            l.textColor = .white
            l.font = .boldSystemFont(ofSize: 13)
            l.backgroundColor = UIColor(white: 0, alpha: 0.6)
            l.textAlignment = .center
            l.layer.cornerRadius = 6
            l.clipsToBounds = true
            l.isHidden = true
            view.addSubview(l)
        }
        note.numberOfLines = 2
        note.backgroundColor = UIColor(red: 0.94, green: 0.71, blue: 0.16, alpha: 1)
        note.textColor = .black
        stage.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:))))

        studio.onState = { [weak self] s, g in self?.word = s; self?.good = g; self?.refresh() }
        studio.onOpen = { [weak self] in self?.arrived() }
        studio.prepare { [weak self] why in if let w = why { self?.say(w) } }
        snapTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 12, repeats: true) { [weak self] _ in self?.snap() }
        clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        let n = NotificationCenter.default
        n.addObserver(self, selector: #selector(away), name: UIApplication.didEnterBackgroundNotification, object: nil)
        n.addObserver(self, selector: #selector(back), name: UIApplication.willEnterForegroundNotification, object: nil)
        UIApplication.shared.isIdleTimerDisabled = true
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            snapTimer?.invalidate()
            clock?.invalidate()
            studio.close()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func button(_ t: String, _ a: Selector) -> UIButton {
        let b = UIButton(type: .system)
        b.setTitle(t, for: .normal)
        b.setTitleColor(.white, for: .normal)
        b.titleLabel?.font = .boldSystemFont(ofSize: 14)
        b.titleLabel?.adjustsFontSizeToFitWidth = true
        b.backgroundColor = UIColor(red: 0.07, green: 0.18, blue: 0.14, alpha: 1)
        b.layer.cornerRadius = 9
        b.addTarget(self, action: a, for: .touchUpInside)
        return b
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let s = view.bounds.inset(by: view.safeAreaInsets), barH: CGFloat = 42
        let side: CGFloat = full ? 0 : min(360, s.width * 0.4)
        let area = full ? view.bounds : CGRect(x: s.minX, y: s.minY + 4, width: s.width - side - 8, height: s.height - barH - 12)
        let w = min(area.width, area.height * 16 / 9), h = w * 9 / 16
        stage.frame = CGRect(x: area.midX - w / 2, y: area.minY + (area.height - h) / 2, width: w, height: h)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preview.frame = stage.bounds
        CATransaction.commit()
        graphics.transform = .identity
        graphics.bounds = CGRect(x: 0, y: 0, width: Studio.width, height: Studio.height)
        graphics.center = CGPoint(x: w / 2, y: h / 2)
        graphics.transform = CGAffineTransform(scaleX: w / CGFloat(Studio.width), y: h / CGFloat(Studio.height))
        scoring.isHidden = full
        if !full { scoring.frame = CGRect(x: s.maxX - side, y: s.minY, width: side, height: s.height) }
        bar.frame = CGRect(x: s.minX + 4, y: s.maxY - barH - 4, width: (full ? min(s.width, 620) : s.width - side - 12) - 8, height: barH)
        bar.alpha = full ? 0.75 : 1
        place()
        let o = view.window?.windowScene?.interfaceOrientation ?? .landscapeRight
        studio.turn(o)
        if let c = preview.connection, c.isVideoOrientationSupported { c.videoOrientation = o == .landscapeLeft ? .landscapeLeft : .landscapeRight }
    }
    private func place() {
        let n = status.intrinsicContentSize
        status.frame = CGRect(x: stage.frame.maxX - n.width - 24, y: stage.frame.minY + 8, width: n.width + 16, height: 24)
        let m = note.sizeThatFits(CGSize(width: 420, height: 60))
        note.frame = CGRect(x: stage.frame.midX - (m.width + 24) / 2, y: stage.frame.maxY - 60, width: m.width + 24, height: m.height + 14)
    }

    private func snap() {
        guard !busy, studio.isLive || studio.isRecording, UIApplication.shared.applicationState == .active else { return }
        busy = true
        let c = WKSnapshotConfiguration()
        c.afterScreenUpdates = false
        c.snapshotWidth = NSNumber(value: Double(Studio.width) / Double(UIScreen.main.scale))
        graphics.takeSnapshot(with: c) { [weak self] image, _ in
            self?.busy = false
            if let i = image?.cgImage { self?.studio.show(i) }
        }
    }

    private func time(_ d: Date) -> String { let s = Int(Date().timeIntervalSince(d)); return String(format: "%d:%02d", s / 60, s % 60) }
    private func refresh() {
        var t = word
        if good, let d = studio.liveSince { t = "LIVE " + time(d) + (studio.slow ? "  Weak internet" : "") }
        if let d = studio.recordingSince { t += (t.isEmpty ? "" : "  ") + "REC " + time(d) }
        status.text = t
        status.isHidden = t.isEmpty
        status.backgroundColor = good ? UIColor(red: 0.83, green: 0.13, blue: 0.18, alpha: 1) : UIColor(white: 0, alpha: 0.6)
        liveB.setTitle(studio.isLive ? "Stop live" : "Go live", for: .normal)
        recB.setTitle(studio.isRecording ? "Stop" : "Record", for: .normal)
        place()
    }
    private func say(_ s: String) {
        note.text = s
        note.isHidden = false
        place()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in if self?.note.text == s { self?.note.isHidden = true } }
    }

    // MARK: buttons

    @objc private func leave() {
        guard studio.isLive || studio.isRecording else { dismiss(animated: true); return }
        let a = UIAlertController(title: "Stop and close?", message: nil, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Keep going", style: .cancel))
        a.addAction(UIAlertAction(title: "Stop", style: .destructive) { _ in
            if self.studio.isRecording { self.studio.stopRecording { _ in self.dismiss(animated: true) } } else { self.dismiss(animated: true) }
        })
        present(a, animated: true)
    }
    @objc private func flip() { studio.flip(); zoomNow = 1 }
    @objc private func mic() { studio.muted.toggle(); micB.setTitle(studio.muted ? "Mic off" : "Mic on", for: .normal) }
    @objc private func toggleFull() { full.toggle(); fullB.setTitle(full ? "Scoring" : "Full view", for: .normal); view.setNeedsLayout() }
    @objc private func pinch(_ g: UIPinchGestureRecognizer) { if g.state == .began { zoomFrom = zoomNow }; zoomNow = studio.zoom(zoomFrom * g.scale) }
    @objc private func record() {
        if studio.isRecording { studio.stopRecording { [weak self] s in self?.say(s); self?.refresh() } } else { studio.record { [weak self] e in if let e = e { self?.say(e) }; self?.refresh() } }
    }
    @objc private func live() {
        if studio.isLive {
            let a = UIAlertController(title: "Stop the live video?", message: nil, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "Keep going", style: .cancel))
            a.addAction(UIAlertAction(title: "Stop", style: .destructive) { _ in self.studio.stopLive(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.refresh() } })
            present(a, animated: true)
            return
        }
        let a = UIAlertController(title: "Go live", message: "Where?", preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Facebook", style: .default) { _ in self.ask("fb") })
        a.addAction(UIAlertAction(title: "YouTube", style: .default) { _ in self.ask("yt") })
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(a, animated: true)
    }
    private func ask(_ w: String) {
        let fb = w == "fb", d = UserDefaults.standard
        let a = UIAlertController(title: fb ? "Facebook" : "YouTube", message: fb ? "Live Producer, Streaming software: copy the stream key and paste it here" : "YouTube Studio, Go live, Stream: copy the stream key and paste it here", preferredStyle: .alert)
        a.addTextField { f in
            f.placeholder = "Stream key"
            f.isSecureTextEntry = true
            f.clearButtonMode = .whileEditing
            f.text = d.string(forKey: "key_" + w) ?? self.keys[w] ?? ""
        }
        a.addAction(UIAlertAction(title: "Start", style: .default) { _ in
            var k = (a.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            for p in ["/rtmp/", "/live2/"] { if let r = k.range(of: p) { k = String(k[r.upperBound...]) } }
            if k.isEmpty { self.say("Paste the stream key"); return }
            if k.hasPrefix("http") { self.say("This is a page link, not a stream key"); return }
            d.set(k, forKey: "key_" + w)
            self.facebook = fb
            self.studio.goLive(address: fb ? "rtmps://live-api-s.facebook.com:443/rtmp" : "rtmps://a.rtmps.youtube.com:443/live2", key: k)
        })
        a.addAction(UIAlertAction(title: fb ? "Open Live Producer" : "Open YouTube Studio", style: .default) { _ in
            // Google does not allow signing in inside an app
            if fb { self.producer() } else { UIApplication.shared.open(URL(string: "https://studio.youtube.com/channel/UC/livestreaming")!, options: [:], completionHandler: nil) }
        })
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(a, animated: true)
    }
    /// Facebook waits for its own Go live button. Its page opens here, because the camera stops when another app is opened.
    private func arrived() {
        refresh()
        guard facebook, presentedViewController == nil else { return }
        facebook = false
        let a = UIAlertController(title: "Facebook is receiving the picture", message: "Now press Go live in Live Producer. The camera keeps running.", preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Open Live Producer", style: .default) { _ in self.producer() })
        a.addAction(UIAlertAction(title: "Already live", style: .cancel))
        present(a, animated: true)
    }
    private func producer() { let p = ProducerController(); p.modalPresentationStyle = .overFullScreen; present(p, animated: true) }

    // MARK: background

    @objc private func away() {
        guard studio.isLive else { return }
        task = UIApplication.shared.beginBackgroundTask { [weak self] in self?.end() }
        studio.background(true)
    }
    @objc private func back() { studio.background(false); end() }
    private func end() { if task != .invalid { UIApplication.shared.endBackgroundTask(task); task = .invalid } }
}

/// Facebook Live Producer as a computer page, over the running camera.
final class ProducerController: UIViewController, WKUIDelegate {
    private var web: WKWebView!
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var prefersStatusBarHidden: Bool { true }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let c = WKWebViewConfiguration()
        c.defaultWebpagePreferences.preferredContentMode = .desktop
        web = WKWebView(frame: .zero, configuration: c)
        web.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"
        web.uiDelegate = self
        web.translatesAutoresizingMaskIntoConstraints = false
        let b = UIButton(type: .system)
        b.setTitle("Back to camera", for: .normal)
        b.setTitleColor(.white, for: .normal)
        b.titleLabel?.font = .boldSystemFont(ofSize: 16)
        b.backgroundColor = UIColor(red: 0.83, green: 0.13, blue: 0.18, alpha: 1)
        b.addTarget(self, action: #selector(done), for: .touchUpInside)
        b.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(web)
        view.addSubview(b)
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            b.topAnchor.constraint(equalTo: g.topAnchor), b.leadingAnchor.constraint(equalTo: g.leadingAnchor), b.trailingAnchor.constraint(equalTo: g.trailingAnchor), b.heightAnchor.constraint(equalToConstant: 38),
            web.topAnchor.constraint(equalTo: b.bottomAnchor), web.leadingAnchor.constraint(equalTo: g.leadingAnchor), web.trailingAnchor.constraint(equalTo: g.trailingAnchor), web.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        web.load(URLRequest(url: URL(string: "https://www.facebook.com/live/producer")!))
    }
    @objc private func done() { dismiss(animated: true) }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { webView.load(action.request); return nil }
}
