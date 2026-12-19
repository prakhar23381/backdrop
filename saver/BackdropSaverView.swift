import ScreenSaver
import WebKit

/// Generic screen saver: shows whichever wallpaper the Backdrop app last copied into Resources/web.
/// Resources/web/.backdrop-query holds the URL query to load it with.
@objc(BackdropSaverView)
final class BackdropSaverView: ScreenSaverView {
    private var web: WKWebView?

    override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        animationTimeInterval = 1.0  // the page animates itself

        let bundle = Bundle(for: BackdropSaverView.self)
        let config = WKWebViewConfiguration()
        if let js = bundle.url(forResource: "inject", withExtension: "js").flatMap({ try? String(contentsOf: $0, encoding: .utf8) }) {
            config.userContentController.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            if isPreview {  // small tile in System Settings: keep it cheap
                config.userContentController.addUserScript(WKUserScript(source: "window.__backdrop && window.__backdrop.setFps(24)", injectionTime: .atDocumentStart, forMainFrameOnly: true))
            }
        }
        let web = WKWebView(frame: bounds, configuration: config)
        web.autoresizingMask = [.width, .height]
        web.setValue(false, forKey: "drawsBackground")
        addSubview(web)
        self.web = web

        if let page = bundle.url(forResource: "index", withExtension: "html", subdirectory: "web") {
            let dir = page.deletingLastPathComponent()
            let query = (try? String(contentsOf: dir.appendingPathComponent(".backdrop-query"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let url = query.isEmpty ? page : URL(string: page.absoluteString + "?" + query) ?? page
            web.loadFileURL(url, allowingReadAccessTo: dir)
        }

        // Since macOS 14 the legacyScreenSaver host can keep running after the saver is dismissed.
        // Pause on "willstop" and quit the host shortly after.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(saverWillStop),
            name: NSNotification.Name("com.apple.screensaver.willstop"), object: nil)
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }
    deinit { DistributedNotificationCenter.default().removeObserver(self) }

    override func startAnimation() { super.startAnimation(); setPaused(false) }
    override func stopAnimation() { super.stopAnimation(); setPaused(true) }
    override func draw(_ rect: NSRect) { NSColor.black.setFill(); rect.fill() }
    override var hasConfigureSheet: Bool { false }
    override var configureSheet: NSWindow? { nil }

    @objc private func saverWillStop() {
        setPaused(true)
        guard !isPreview else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { exit(0) }
    }

    private func setPaused(_ paused: Bool) {
        web?.evaluateJavaScript("window.__backdrop && window.__backdrop.pause(\(paused))", completionHandler: nil)
    }
}
