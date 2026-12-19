import AppKit
import AVFoundation
import ServiceManagement
import VideoToolbox
import WebKit

// Backdrop: a menu-bar app that turns any folder with an index.html into a live desktop wallpaper,
// screen saver and (via a looping video in macOS's Aerial wallpaper slot) lock screen, and switches
// all three in one click.

let fm = FileManager.default
let home = fm.homeDirectoryForCurrentUser
let supportDir = home.appendingPathComponent("Library/Application Support/Backdrop")
let aerialsDir = home.appendingPathComponent("Library/Application Support/com.apple.wallpaper/aerials")
let wallpaperStore = home.appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
let saverBundle = home.appendingPathComponent("Library/Screen Savers/Backdrop.saver")
/// The one Aerial entry Backdrop owns. Its video file is replaced whenever you switch wallpapers.
let lockAssetID = "56981ECE-B070-471D-80F2-44FC1989E254"
let lockSubcategoryID = "B4C7D0A1-3E2F-4C1B-9A8D-5E6F7A8B9C0D"
let landscapesCategoryID = "A33A55D9-EDEA-4596-A850-6C10B54FBBB5"
let defaults = UserDefaults.standard

func log(_ s: String) { NSLog("Backdrop: %@", s) }

// MARK: - library

struct WallpaperConfig: Decodable {
    var name: String?
    var desktopQuery: String?   // URL query for the live desktop, e.g. "lite=1"
    var saverQuery: String?     // URL query for the screen saver
    var recordQuery: String?    // extra URL query when recording the lock-screen video
    var lockSeconds: Double?    // length of the lock-screen loop (default 120)
}

struct Wallpaper {
    let id: String
    let name: String
    let folder: URL
    let config: WallpaperConfig

    var page: URL { folder.appendingPathComponent("index.html") }
    var dataDir: URL { supportDir.appendingPathComponent(id) }
    var lockVideo: URL { dataDir.appendingPathComponent("lock.mov") }
    var thumbnail: URL { dataDir.appendingPathComponent("thumb.png") }
    var metaFile: URL { dataDir.appendingPathComponent("meta.json") }

    /// Newest modification time among the page and its config.
    var sourceDate: Date {
        [page, folder.appendingPathComponent("backdrop.json")]
            .compactMap { try? fm.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
            .max() ?? .distantPast
    }

    var lockUpToDate: Bool {
        guard fm.fileExists(atPath: lockVideo.path),
              let data = try? Data(contentsOf: metaFile),
              let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rendered = meta["source"] as? Double else { return false }
        return rendered >= sourceDate.timeIntervalSince1970 - 1
    }

    func url(query: String?) -> URL {
        guard let q = query, !q.isEmpty else { return page }
        return URL(string: page.absoluteString + "?" + q) ?? page
    }
}

enum Library {
    /// Folders whose subfolders are scanned for wallpapers.
    static var roots: [String] {
        get { defaults.stringArray(forKey: "roots") ?? [] }
        set { defaults.set(newValue, forKey: "roots") }
    }
    /// Individual wallpaper folders added by hand.
    static var folders: [String] {
        get { defaults.stringArray(forKey: "folders") ?? [] }
        set { defaults.set(newValue, forKey: "folders") }
    }

    static func scan() -> [Wallpaper] {
        var dirs: [URL] = folders.map { URL(fileURLWithPath: $0) }
        for root in roots {
            let r = URL(fileURLWithPath: root)
            let kids = (try? fm.contentsOfDirectory(at: r, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
            dirs += kids.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        var seen = Set<String>(), ids = Set<String>(), out: [Wallpaper] = []
        for d in dirs where fm.fileExists(atPath: d.appendingPathComponent("index.html").path) {
            let path = d.standardizedFileURL.path
            if !seen.insert(path).inserted { continue }
            var config = WallpaperConfig()
            if let data = try? Data(contentsOf: d.appendingPathComponent("backdrop.json")),
               let c = try? JSONDecoder().decode(WallpaperConfig.self, from: data) { config = c }
            var id = d.lastPathComponent.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
            while ids.contains(id) { id += "-2" }
            ids.insert(id)
            out.append(Wallpaper(id: id, name: config.name ?? title(of: d) ?? d.lastPathComponent, folder: d, config: config))
        }
        return out
    }

    /// The page's <title>, up to the first dash: "Shoreline — ASCII waves" -> "Shoreline".
    static func title(of dir: URL) -> String? {
        guard let html = try? String(contentsOf: dir.appendingPathComponent("index.html"), encoding: .utf8),
              let a = html.range(of: "<title>"), let b = html.range(of: "</title>", range: a.upperBound..<html.endIndex) else { return nil }
        var t = String(html[a.upperBound..<b.lowerBound])
        for sep in [" — ", " – ", " - ", " | "] { if let r = t.range(of: sep) { t = String(t[..<r.lowerBound]) } }
        t = t.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : t
    }
}

let injectJS: String = Bundle.main.url(forResource: "inject", withExtension: "js")
    .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""

func makeWebView(frame: NSRect, fps: Int) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.userContentController.addUserScript(WKUserScript(source: injectJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    if fps > 0 {
        config.userContentController.addUserScript(WKUserScript(source: "window.__backdrop.setFps(\(fps))", injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }
    let web = WKWebView(frame: frame, configuration: config)
    web.setValue(false, forKey: "drawsBackground")
    return web
}

@discardableResult
func run(_ tool: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
}

// MARK: - screen saver

enum Saver {
    static var installed: Bool { fm.fileExists(atPath: saverBundle.path) }

    /// Is Backdrop.saver the chosen screen saver?
    static var selected: Bool { storeChoice(key: "Idle").contains("Backdrop.saver") }

    /// Copies the wallpaper's folder into the saver bundle and re-signs it.
    static func install(_ w: Wallpaper) throws {
        guard installed else { throw NSError(domain: "Backdrop", code: 1, userInfo: [NSLocalizedDescriptionKey: "Backdrop.saver isn't installed"]) }
        let web = saverBundle.appendingPathComponent("Contents/Resources/web")
        try? fm.removeItem(at: web)
        try copyFolder(w.folder, to: web)
        try (w.config.saverQuery ?? "").write(to: web.appendingPathComponent(".backdrop-query"), atomically: true, encoding: .utf8)
        run("/usr/bin/codesign", ["--force", "--sign", "-", saverBundle.path])
    }

    /// Copies a wallpaper folder, skipping hidden files, build output and app bundles.
    static func copyFolder(_ src: URL, to dst: URL) throws {
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)
        let skip: Set<String> = ["build", "node_modules", ".git"]
        for item in try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            let name = item.lastPathComponent
            if skip.contains(name) || name.hasSuffix(".app") || name.hasSuffix(".saver") { continue }
            try fm.copyItem(at: item, to: dst.appendingPathComponent(name))
        }
    }
}

/// Raw bytes of the system wallpaper store's choice for "Desktop" or "Idle" (as a lossy string, to search in).
func storeChoice(key: String) -> String {
    guard let data = try? Data(contentsOf: wallpaperStore),
          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let sys = plist["SystemDefault"] as? [String: Any],
          let entry = sys[key] as? [String: Any],
          let content = entry["Content"] as? [String: Any],
          let choices = content["Choices"] as? [[String: Any]] else { return "" }
    return choices.map { c in
        let conf = (c["Configuration"] as? Data).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return "\(c["Provider"] ?? "") \(conf)"
    }.joined(separator: " ")
}

// MARK: - lock screen (Aerial slot)

enum Lock {
    static var videos: URL { aerialsDir.appendingPathComponent("videos") }
    static var manifest: URL { aerialsDir.appendingPathComponent("manifest/entries.json") }

    /// Is Backdrop's Aerial the system wallpaper (which is what the lock screen shows)?
    static var selected: Bool { storeChoice(key: "Desktop").contains(lockAssetID) }

    /// Adds Backdrop's entry to the Aerial manifest if it's missing (macOS can refresh that file).
    static func ensureManifestEntry() throws {
        let data = try Data(contentsOf: manifest)
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var assets = root["assets"] as? [[String: Any]],
              var categories = root["categories"] as? [[String: Any]] else { throw err("Aerial manifest has an unexpected format") }
        if assets.contains(where: { $0["id"] as? String == lockAssetID }) { return }

        let thumb = videos.deletingLastPathComponent().appendingPathComponent("thumbnails/\(lockAssetID).png").absoluteString
        let video = videos.appendingPathComponent("\(lockAssetID).mov").absoluteString
        let cat = categories.firstIndex { $0["id"] as? String == landscapesCategoryID } ?? 0
        assets.append([
            "accessibilityLabel": "Backdrop", "categories": [categories[cat]["id"] ?? landscapesCategoryID],
            "id": lockAssetID, "includeInShuffle": false, "localizedNameKey": "Backdrop", "pointsOfInterest": [String: Any](),
            "preferredOrder": -1000, "previewImage": thumb, "shotID": "BACKDROP", "showInTopLevel": true,
            "subcategories": [lockSubcategoryID], "url-4K-SDR-240FPS": video,
        ])
        var subs = categories[cat]["subcategories"] as? [[String: Any]] ?? []
        subs.removeAll { ($0["representativeAssetID"] as? String) == lockAssetID }
        subs.insert(["id": lockSubcategoryID, "localizedNameKey": "Backdrop", "localizedDescriptionKey": "Backdrop",
                     "preferredOrder": -1000, "previewImage": thumb, "representativeAssetID": lockAssetID], at: 0)
        categories[cat]["subcategories"] = subs
        root["assets"] = assets
        root["categories"] = categories
        let out = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .withoutEscapingSlashes])
        try out.write(to: manifest, options: .atomic)
    }

    /// Puts the wallpaper's rendered loop into Backdrop's Aerial slot and restarts the wallpaper agent.
    static func install(_ w: Wallpaper) throws {
        guard fm.fileExists(atPath: manifest.path) else { throw err("macOS Aerial wallpapers aren't set up on this Mac") }
        try ensureManifestEntry()
        try replace(videos.appendingPathComponent("\(lockAssetID).mov"), with: w.lockVideo)
        if fm.fileExists(atPath: w.thumbnail.path) {
            try replace(aerialsDir.appendingPathComponent("thumbnails/\(lockAssetID).png"), with: w.thumbnail)
        }
        run("/usr/bin/killall", ["WallpaperAgent", "WallpaperAerialsExtension"])  // both relaunch and pick up the new video
    }

    private static func replace(_ dst: URL, with src: URL) throws {
        let tmp = dst.deletingLastPathComponent().appendingPathComponent(".backdrop-tmp-" + dst.lastPathComponent)
        try? fm.removeItem(at: tmp)
        try fm.copyItem(at: src, to: tmp)
        if fm.fileExists(atPath: dst.path) { _ = try fm.replaceItemAt(dst, withItemAt: tmp) } else { try fm.moveItem(at: tmp, to: dst) }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
    }

    static func err(_ s: String) -> NSError { NSError(domain: "Backdrop", code: 2, userInfo: [NSLocalizedDescriptionKey: s]) }
}

// MARK: - lock video renderer

/// Records a wallpaper off-screen, frame by frame, into a seamless HEVC loop: timeline frames
/// [fade, loop+fade), with the last `fade` seconds cross-faded into frames [0, fade).
final class Renderer: NSObject, WKNavigationDelegate {
    let w: Wallpaper
    let fps = 30, fadeSeconds = 4
    var progress: Double = 0
    private let onDone: (Renderer, Error?) -> Void
    private var window: NSWindow!
    private var web: WKWebView!
    private var writer: AVAssetWriter!, input: AVAssetWriterInput!, adaptor: AVAssetWriterInputPixelBufferAdaptor!
    private var pw = 0, ph = 0, i = 0, written = 0
    private var head: [Data] = []
    private var frame: [UInt8] = [], blend: [UInt8] = []
    private var cancelled = false
    private let started = Date()
    private var loopN: Int { Int(w.config.lockSeconds ?? 120) * fps }
    private var fadeN: Int { fadeSeconds * fps }
    private var tmpURL: URL { w.dataDir.appendingPathComponent("lock.partial.mov") }

    init(_ w: Wallpaper, onDone: @escaping (Renderer, Error?) -> Void) {
        self.w = w
        self.onDone = onDone
    }

    func start() {
        try? fm.createDirectory(at: w.dataDir, withIntermediateDirectories: true)
        let size = NSScreen.main?.frame.size ?? NSSize(width: 1680, height: 1050)
        window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: size.width, height: size.height),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        web = makeWebView(frame: NSRect(origin: .zero, size: size), fps: 0)
        web.navigationDelegate = self
        window.contentView = web
        window.orderFrontRegardless()
        let q = ["fps=60", w.config.recordQuery].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "&")
        web.loadFileURL(w.url(query: q), allowingReadAccessTo: w.folder)
    }

    func cancel() { cancelled = true }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            self.web.evaluateJavaScript("window.__backdrop.beginManual(); 1") { _, err in
                if let err = err { self.finish(err); return }
                self.step()
            }
        }
    }

    private func step() {
        if cancelled { finish(Lock.err("cancelled")); return }
        if i >= loopN + fadeN { completeWriting(); return }
        web.evaluateJavaScript("window.__backdrop.step(\(1000.0 / Double(fps))); 1") { _, err in
            if let err = err { self.finish(err); return }
            self.snapshot(attempt: 0)
        }
    }

    /// Snapshots occasionally come back empty (e.g. under memory pressure): retry before giving up.
    private func snapshot(attempt: Int) {
        web.takeSnapshot(with: nil) { img, err in
            if let img = img, let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                self.handle(cg)
            } else if attempt < 8 {
                log("snapshot failed at frame \(self.i) (attempt \(attempt + 1)): \(err?.localizedDescription ?? "no image")")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5 * Double(attempt + 1)) { self.snapshot(attempt: attempt + 1) }
            } else {
                self.finish(err ?? Lock.err("snapshot failed at frame \(self.i)"))
            }
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(Lock.err("the page's web process quit while recording"))
    }

    private func handle(_ cg: CGImage) {
        if pw == 0 {
            pw = cg.width; ph = cg.height
            frame = [UInt8](repeating: 0, count: pw * ph * 4)
            blend = frame
            do { try setupWriter() } catch { finish(error); return }
            saveThumbnail(cg)
        }
        frame.withUnsafeMutableBytes { p in
            let ctx = CGContext(data: p.baseAddress, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: pw, height: ph))
        }
        if i < fadeN {
            head.append((try? (Data(frame) as NSData).compressed(using: .lz4) as Data) ?? Data())
        } else if i < loopN {
            append(frame)
        } else {
            let k = i - loopN
            let hd = (try? (head[k] as NSData).decompressed(using: .lz4) as Data) ?? Data(frame)
            let m = Float(k + 1) / Float(fadeN + 1)
            let s = m * m * (3 - 2 * m)
            let wb = UInt32(s * 256), wa = 256 - wb
            hd.withUnsafeBytes { hb in
                let h = hb.bindMemory(to: UInt8.self)
                frame.withUnsafeBufferPointer { f in
                    blend.withUnsafeMutableBufferPointer { b in
                        for j in 0..<b.count { b[j] = UInt8((UInt32(f[j]) * wa + UInt32(h[j]) * wb) >> 8) }
                    }
                }
            }
            append(blend)
        }
        i += 1
        progress = Double(i) / Double(loopN + fadeN)
        // let the run loop breathe between frames so the menu and desktop stay responsive
        DispatchQueue.main.async { self.step() }
    }

    private func setupWriter() throws {
        try? fm.removeItem(at: tmpURL)
        writer = try AVAssetWriter(outputURL: tmpURL, fileType: .mov)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: pw, AVVideoHeightKey: ph,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 24_000_000,
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
                AVVideoExpectedSourceFrameRateKey: fps, AVVideoMaxKeyFrameIntervalKey: fps * 2,
            ],
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
        ])
        input.expectsMediaDataInRealTime = false
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: pw, kCVPixelBufferHeightKey as String: ph])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Lock.err("couldn't start video writer") }
        writer.startSession(atSourceTime: .zero)
    }

    private func append(_ bytes: [UInt8]) {
        while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.003) }
        var pb: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let buf = pb else { return }
        CVPixelBufferLockBaseAddress(buf, [])
        let dst = CVPixelBufferGetBaseAddress(buf)!, rb = CVPixelBufferGetBytesPerRow(buf)
        bytes.withUnsafeBytes { src in for y in 0..<ph { memcpy(dst + y * rb, src.baseAddress! + y * pw * 4, pw * 4) } }
        CVPixelBufferUnlockBaseAddress(buf, [])
        adaptor.append(buf, withPresentationTime: CMTime(value: CMTimeValue(written), timescale: CMTimeScale(fps)))
        written += 1
    }

    private func saveThumbnail(_ cg: CGImage) {
        let tw = 428, th = 260
        guard let ctx = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        let scale = max(Double(tw) / Double(cg.width), Double(th) / Double(cg.height))
        let dw = Double(cg.width) * scale, dh = Double(cg.height) * scale
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: (Double(tw) - dw) / 2, y: (Double(th) - dh) / 2, width: dw, height: dh))
        if let img = ctx.makeImage(), let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
            try? png.write(to: w.thumbnail)
        }
    }

    private func completeWriting() {
        let source = w.sourceDate.timeIntervalSince1970
        input.markAsFinished()
        writer.finishWriting {
            DispatchQueue.main.async {
                guard self.writer.status == .completed else { self.finish(self.writer.error ?? Lock.err("video writing failed")); return }
                do {
                    try? fm.removeItem(at: self.w.lockVideo)
                    try fm.moveItem(at: self.tmpURL, to: self.w.lockVideo)
                    let meta = try JSONSerialization.data(withJSONObject: ["source": source, "seconds": self.loopN / self.fps,
                                                                           "renderTime": Int(-self.started.timeIntervalSinceNow)])
                    try meta.write(to: self.w.metaFile)
                    self.finish(nil)
                } catch { self.finish(error) }
            }
        }
    }

    private var done = false
    private func finish(_ error: Error?) {
        if done { return }
        done = true
        if error != nil, writer?.status == .writing { writer.cancelWriting() }
        if error != nil { try? fm.removeItem(at: tmpURL) }
        window?.orderOut(nil)
        window?.close()
        web = nil
        head = []; frame = []; blend = []
        onDone(self, error)
    }
}

// MARK: - app

private final class DesktopWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class Controller: NSObject, NSApplicationDelegate, NSWindowDelegate, WKNavigationDelegate, NSMenuDelegate {
    private var views: [(window: NSWindow, web: WKWebView)] = []
    private var statusItem: NSStatusItem!
    private var library: [Wallpaper] = []
    private var renderer: Renderer?
    private var renderQueue: [String] = []
    private var retried = Set<String>()
    private var lastError: String?

    private var userPaused = false, screensAsleep = false, locked = false, saverRunning = false

    private var activeID: String? {
        get { defaults.string(forKey: "active") }
        set { defaults.set(newValue, forKey: "active") }
    }
    private var active: Wallpaper? { library.first { $0.id == activeID } ?? library.first }
    private var onlyWhenFocused: Bool {
        get { defaults.bool(forKey: "onlyWhenFocused") }
        set { defaults.set(newValue, forKey: "onlyWhenFocused") }
    }
    private var fps: Int {
        get { let v = defaults.integer(forKey: "fps"); return v == 0 ? 20 : v }
        set { defaults.set(newValue, forKey: "fps") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        try? fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: "Backdrop")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        library = Library.scan()
        rebuildWindows()

        NotificationCenter.default.addObserver(self, selector: #selector(rebuildWindows), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(screensSlept), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(screensWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(activeAppChanged), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        let dn = DistributedNotificationCenter.default()
        dn.addObserver(self, selector: #selector(saverStarted), name: .init("com.apple.screensaver.didstart"), object: nil)
        dn.addObserver(self, selector: #selector(saverStopped), name: .init("com.apple.screensaver.didstop"), object: nil)
        dn.addObserver(self, selector: #selector(screenLocked), name: .init("com.apple.screenIsLocked"), object: nil)
        dn.addObserver(self, selector: #selector(screenUnlocked), name: .init("com.apple.screenIsUnlocked"), object: nil)
        dn.addObserver(self, selector: #selector(applyRequested(_:)), name: .init("local.backdrop.apply"), object: nil, suspensionBehavior: .deliverImmediately)

        // finish a lock-screen video that was still owed when the app last quit
        if let w = active, Lock.selected, !w.lockUpToDate { enqueueRender(w, front: true) }
        prerenderMissing()
    }

    /// Queue lock-screen videos for wallpapers that don't have an up-to-date one, so switching is instant.
    private func prerenderMissing() {
        for w in library where !w.lockUpToDate && renderer?.w.id != w.id && !renderQueue.contains(w.id) && !retried.contains(w.id) {
            enqueueRender(w, front: false)
        }
    }

    /// `Backdrop --apply <id>` from the command line (or Shortcuts) lands here.
    @objc private func applyRequested(_ n: Notification) {
        library = Library.scan()
        guard let id = n.object as? String, let w = library.first(where: { $0.id == id }) else { return }
        apply(w)
    }

    // MARK: switching

    /// One click: desktop now, screen saver now, lock screen now (or as soon as its video is rendered).
    private func apply(_ w: Wallpaper) {
        activeID = w.id
        lastError = nil
        rebuildWindows()
        do { try Saver.install(w) } catch { lastError = "Screen saver: \(error.localizedDescription)" }
        if w.lockUpToDate {
            installLock(w)
        } else {
            enqueueRender(w, front: true)
        }
    }

    private func installLock(_ w: Wallpaper) {
        do { try Lock.install(w) } catch { lastError = "Lock screen: \(error.localizedDescription)" }
    }

    private func enqueueRender(_ w: Wallpaper, front: Bool) {
        if renderer?.w.id == w.id { return }
        renderQueue.removeAll { $0 == w.id }
        if front { renderQueue.insert(w.id, at: 0) } else { renderQueue.append(w.id) }
        startNextRender()
    }

    private func startNextRender() {
        guard renderer == nil, !renderQueue.isEmpty else { return }
        let id = renderQueue.removeFirst()
        guard let w = library.first(where: { $0.id == id }) else { startNextRender(); return }
        let r = Renderer(w) { [weak self] r, error in
            guard let self = self else { return }
            self.renderer = nil
            if let error = error {
                let msg = (error as NSError).localizedDescription
                if msg != "cancelled" && !self.retried.contains(r.w.id) {
                    self.retried.insert(r.w.id)          // one automatic retry from scratch
                    self.renderQueue.insert(r.w.id, at: 0)
                } else if msg != "cancelled" {
                    self.lastError = "Rendering \(r.w.name): \(msg)"
                }
            } else if r.w.id == self.active?.id {
                self.retried.remove(r.w.id)
                self.installLock(r.w)
            }
            self.startNextRender()
        }
        renderer = r
        r.start()
    }

    // MARK: desktop windows

    @objc private func rebuildWindows() {
        for v in views { v.window.orderOut(nil); v.window.close() }
        views.removeAll()
        guard let w = active else { return }
        for screen in NSScreen.screens {
            let window = DesktopWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.setFrame(screen.frame, display: false)
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
            window.ignoresMouseEvents = true
            window.isOpaque = true
            window.hasShadow = false
            window.backgroundColor = .black
            window.isReleasedWhenClosed = false
            window.delegate = self

            let web = makeWebView(frame: NSRect(origin: .zero, size: screen.frame.size), fps: fps)
            web.autoresizingMask = [.width, .height]
            web.navigationDelegate = self
            window.contentView = web
            web.loadFileURL(w.url(query: w.config.desktopQuery), allowingReadAccessTo: w.folder)
            window.orderBack(nil)
            views.append((window, web))
        }
        applyPause()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { applyPause() }
    func windowDidChangeOcclusionState(_ notification: Notification) { applyPause() }

    private func applyPause() {
        let desktopFocused = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
        let global = userPaused || screensAsleep || locked || saverRunning || (onlyWhenFocused && !desktopFocused)
        for v in views {
            let hidden = !v.window.occlusionState.contains(.visible)
            v.web.evaluateJavaScript("window.__backdrop && window.__backdrop.pause(\(global || hidden))", completionHandler: nil)
        }
        statusItem?.button?.appearsDisabled = userPaused
    }

    @objc private func activeAppChanged() { applyPause() }
    @objc private func screensSlept() { screensAsleep = true; applyPause() }
    @objc private func screensWoke() { screensAsleep = false; applyPause() }
    @objc private func saverStarted() { saverRunning = true; applyPause() }
    @objc private func saverStopped() { saverRunning = false; applyPause() }
    @objc private func screenLocked() { locked = true; applyPause() }
    @objc private func screenUnlocked() { locked = false; applyPause() }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        library = Library.scan()
        prerenderMissing()   // picks up wallpaper folders created since launch
        menu.removeAllItems()
        let current = active

        if library.isEmpty {
            menu.addItem(disabled("No wallpapers yet. Add a folder with an index.html."))
        }
        for w in library {
            let item = item(w.name, #selector(chooseWallpaper(_:)))
            item.representedObject = w.id
            item.state = w.id == current?.id ? .on : .off
            if let img = NSImage(contentsOf: w.thumbnail) {
                img.size = NSSize(width: 48, height: 30)
                item.image = img
            }
            menu.addItem(item)
        }

        menu.addItem(.separator())
        if let w = current {
            menu.addItem(disabled("Desktop: \(w.name)"))
            if !Saver.installed {
                menu.addItem(disabled("Screen saver: Backdrop.saver isn't installed"))
            } else if Saver.selected {
                menu.addItem(disabled("Screen saver: \(w.name)"))
            } else {
                menu.addItem(item("Screen saver: choose “Backdrop” in Settings…", #selector(openSaverSettings)))
            }
            if let r = renderer, r.w.id == w.id {
                menu.addItem(disabled("Lock screen: rendering video… \(Int(r.progress * 100))%"))
            } else if !Lock.selected {
                menu.addItem(item("Lock screen: choose “Backdrop” under Landscapes…", #selector(openWallpaperSettings)))
            } else if w.lockUpToDate {
                menu.addItem(disabled("Lock screen: \(w.name)"))
            } else {
                menu.addItem(disabled("Lock screen: video waiting to render"))
            }
        }
        if let r = renderer, r.w.id != current?.id {
            menu.addItem(disabled("Rendering \(r.w.name) lock video… \(Int(r.progress * 100))%"))
        }
        if let e = lastError { menu.addItem(disabled("⚠︎ " + e)) }

        menu.addItem(.separator())
        menu.addItem(item(userPaused ? "Resume" : "Pause", #selector(togglePause)))
        menu.addItem(item("Reload Wallpaper", #selector(reload)))
        let more = NSMenuItem(title: "More", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        if let w = current {
            sub.addItem(item(w.lockUpToDate ? "Re-render Lock Screen Video" : "Render Lock Screen Video Now", #selector(rerender)))
            sub.addItem(item("Show “\(w.name)” in Finder", #selector(revealCurrent)))
        }
        if renderer != nil { sub.addItem(item("Stop Rendering", #selector(stopRender))) }
        sub.addItem(.separator())
        sub.addItem(item("Add Wallpaper Folder…", #selector(addFolder)))
        sub.addItem(item("Add Folder of Wallpapers…", #selector(addRoot)))
        sub.addItem(.separator())
        let focus = item("Animate Only When Desktop Is Active", #selector(toggleFocus))
        focus.state = onlyWhenFocused ? .on : .off
        sub.addItem(focus)
        let rate = NSMenuItem(title: "Frame Rate", action: nil, keyEquivalent: "")
        let rates = NSMenu()
        for f in [15, 20, 30, 60] {
            let r = item("\(f) fps" + (f == 20 ? " (default)" : ""), #selector(chooseFps(_:)))
            r.tag = f
            r.state = f == fps ? .on : .off
            rates.addItem(r)
        }
        rate.submenu = rates
        sub.addItem(rate)
        let login = item("Open at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        sub.addItem(login)
        more.submenu = sub
        menu.addItem(more)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Backdrop", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        return i
    }
    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    @objc private func chooseWallpaper(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let w = library.first(where: { $0.id == id }) else { return }
        apply(w)
    }
    @objc private func togglePause() { userPaused.toggle(); applyPause() }
    @objc private func reload() { library = Library.scan(); rebuildWindows() }
    @objc private func rerender() { if let w = active { try? fm.removeItem(at: w.metaFile); enqueueRender(w, front: true) } }
    @objc private func stopRender() { renderer?.cancel(); renderQueue.removeAll() }
    @objc private func revealCurrent() { if let w = active { NSWorkspace.shared.activateFileViewerSelecting([w.page]) } }
    @objc private func toggleFocus() { onlyWhenFocused.toggle(); applyPause() }
    @objc private func chooseFps(_ sender: NSMenuItem) {
        fps = sender.tag
        for v in views { v.web.evaluateJavaScript("window.__backdrop && window.__backdrop.setFps(\(fps))", completionHandler: nil) }
    }
    @objc private func openSaverSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.ScreenSaver-Settings.extension")!)
    }
    @objc private func openWallpaperSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension")!)
    }

    @objc private func addFolder() { pickFolder(message: "Choose a wallpaper folder (it must contain an index.html).") { Library.folders.append($0.path) } }
    @objc private func addRoot() { pickFolder(message: "Choose a folder: every subfolder with an index.html becomes a wallpaper.") { Library.roots.append($0.path) } }

    private func pickFolder(message: String, _ add: (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = message
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url { add(url); library = Library.scan() }
    }

    @objc private func toggleLogin() {
        let s = SMAppService.mainApp
        do { if s.status == .enabled { try s.unregister() } else { try s.register() } } catch { lastError = "Open at Login: \(error.localizedDescription)" }
    }
}

// Command line:
//   Backdrop --login on|off        toggle Open at Login
//   Backdrop --list                list the wallpapers it finds
//   Backdrop --apply <id>          switch the running app to a wallpaper
//   Backdrop --render <id>         render a wallpaper's lock-screen video without installing it
if let i = CommandLine.arguments.firstIndex(of: "--login"), i + 1 < CommandLine.arguments.count {
    let s = SMAppService.mainApp
    do {
        if CommandLine.arguments[i + 1] == "on" { try s.register() } else { try s.unregister() }
        print("Open at Login: \(s.status == .enabled ? "on" : s.status == .requiresApproval ? "needs approval in Login Items" : "off")")
        exit(0)
    } catch { print("Open at Login failed: \(error.localizedDescription)"); exit(1) }
}
if let i = CommandLine.arguments.firstIndex(of: "--apply"), i + 1 < CommandLine.arguments.count {
    // ask the running app to switch desktop, screen saver and lock screen to this wallpaper
    DistributedNotificationCenter.default().postNotificationName(.init("local.backdrop.apply"), object: CommandLine.arguments[i + 1], deliverImmediately: true)
    exit(0)
}
if CommandLine.arguments.contains("--list") {
    for w in Library.scan() { print("\(w.id)\t\(w.name)\t\(w.folder.path)\tlock video: \(w.lockUpToDate ? "ready" : "not rendered")") }
    exit(0)
}

if let i = CommandLine.arguments.firstIndex(of: "--render"), i + 1 < CommandLine.arguments.count {
    // render one wallpaper's lock-screen video and exit (does not install it)
    guard let w = Library.scan().first(where: { $0.id == CommandLine.arguments[i + 1] }) else { print("no wallpaper with that id (see --list)"); exit(1) }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let r = Renderer(w) { r, error in
        if let error = error { print("failed: \(error.localizedDescription)"); exit(1) }
        print("rendered \(r.w.lockVideo.path)"); exit(0)
    }
    r.start()
    Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in print("\(Int(r.progress * 100))%") }
    app.run()
}

let app = NSApplication.shared
let controller = Controller()
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
