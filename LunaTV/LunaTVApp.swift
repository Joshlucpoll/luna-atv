import GameController
import SwiftUI
import UIKit

// tvOS has no public WebKit, but WebKit.framework ships on the device. It is loaded at runtime and
// driven through @objc protocol shims, since the tvOS SDK has no WebKit headers. Personal build only.
@objc private protocol WebViewShim {
    @objc(loadRequest:) func load(_ request: URLRequest) -> AnyObject?
    @objc(evaluateJavaScript:completionHandler:) func evaluate(_ js: String, completionHandler: ((Any?, Error?) -> Void)?)
}
@objc private protocol UserContentShim {
    @objc(addUserScript:) func addUserScript(_ script: AnyObject)
    @objc(addScriptMessageHandler:name:) func addHandler(_ handler: AnyObject, name: String)
}
@objc private protocol CookieStoreShim {
    @objc(setCookie:completionHandler:) func setCookie(_ cookie: HTTPCookie, completionHandler: (() -> Void)?)
}

private let chromeUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/146.0.0.0 Safari/537.36"
/// Dev files (log, cmd.js, switches). Caches, because a real Apple TV lets apps write only there and to tmp.
private let devFolder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]

/// Receives page-script messages. Main frame over https only; each handler is limited to the pages that need it.
final class ScriptHandler: NSObject {
    var onRTC: ((Any) -> Void)?
    var onPrompt: (([String: Any], String) -> Void)?
    var onRecent: ((Any) -> Void)?
    @objc(userContentController:didReceiveScriptMessage:)
    func receive(_ controller: AnyObject, message: NSObject) {
        let frame = message.value(forKey: "frameInfo") as? NSObject
        let origin = frame?.value(forKey: "securityOrigin") as? NSObject
        let host = (origin?.value(forKey: "host") as? String ?? "").lowercased()
        let https = (origin?.value(forKey: "protocol") as? String)?.lowercased() == "https"
        let amazon = ["amazon.co.uk", "amazon.com"].contains { host == $0 || host.hasSuffix("." + $0) }
        let luna = host == "luna.amazon.co.uk"
        let name = message.value(forKey: "name") as? String
        let body = message.value(forKey: "body") as Any
        guard frame?.value(forKey: "mainFrame") as? Bool == true, https else { return reject(name, host) }
        switch name {
        case "rtc" where luna: onRTC?(body)
        // Other Amazon pages may only tell native to drop a stream the previous page left behind.
        case "rtc" where amazon && (body as? [String: Any])?["op"] as? String == "reset": onRTC?(body)
        case "recent" where luna: onRecent?(body)
        case "recent" where amazon: onRecent?([[String: Any]]())  // sign-in pages can only clear the Top Shelf
        // Any https page may ask for text entry (third-party account linking too); native shows it only
        // straight after the user pressed Select, and names non-Amazon hosts.
        case "prompt": (body as? [String: Any]).map { onPrompt?($0, amazon ? "" : host) }
        case "log" where amazon: Log.write("JS: \(body)")
        default: reject(name, host)
        }
    }
    private func reject(_ name: String?, _ host: String) { Log.write("rejected \(name ?? "?") message from \(host.isEmpty ? "?" : host)") }
}

/// Dev log file. Safe from any thread: appends happen in order on one serial queue.
enum Log {
    static let url = devFolder.appendingPathComponent("console.log")
    private static let queue = DispatchQueue(label: "LunaTV.log")
    private static var handle: FileHandle?
    static func write(_ line: String) {
        print("LunaTV", line)
        queue.async {
            if handle == nil {
                FileManager.default.createFile(atPath: url.path, contents: nil)
                handle = try? FileHandle(forWritingTo: url)
                _ = try? handle?.seekToEnd()
            }
            if let h = handle, ((try? h.offset()) ?? 0) > 20_000_000 { try? h.truncate(atOffset: 0) }  // cap at 20 MB
            try? handle?.write(contentsOf: Data((line + "\n").utf8))
        }
    }
    static func clear() {
        queue.async { try? handle?.close(); handle = nil; try? FileManager.default.removeItem(at: url) }
    }
}

/// GCEventViewController so controller buttons reach the game instead of tvOS (B/Menu would exit the app).
final class ViewController: GCEventViewController {
    private var web: UIView?
    private var bridge: RTCBridge?
    private let handler = ScriptHandler()
    private var pads: GamepadBridge?
    private var cmdTimer: Timer?
    private var evaluate: ((String) -> Void)?

    deinit {
        cmdTimer?.invalidate()
        pads?.stop()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        controllerUserInteractionEnabled = false
        Log.clear()
        dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_NOW)
        let allocSel = NSSelectorFromString("alloc")
        let scriptSel = NSSelectorFromString("initWithSource:injectionTime:forMainFrameOnly:")
        let webSel = NSSelectorFromString("initWithFrame:configuration:")
        guard let configClass = NSClassFromString("WKWebViewConfiguration") as? NSObject.Type,
              let webClass = NSClassFromString("WKWebView") as? NSObject.Type, webClass.instancesRespond(to: webSel),
              let scriptClass = NSClassFromString("WKUserScript") as? NSObject.Type, scriptClass.instancesRespond(to: scriptSel)
        else { return fail("WebKit isn't available on this Apple TV.") }
        // WebKit may check conformance; the protocol is only registered once something references it.
        if let proto = objc_getProtocol("WKScriptMessageHandler") { class_addProtocol(ScriptHandler.self, proto) }
        else { Log.write("WKScriptMessageHandler protocol not found; continuing") }

        let config = configClass.init()
        config.setValue(true, forKey: "allowsInlineMediaPlayback")
        config.setValue(0, forKey: "mediaTypesRequiringUserActionForPlayback")
        guard let prefs = config.value(forKey: "preferences") as? NSObject,
              let controller = config.value(forKey: "userContentController") as? NSObject else { return fail("WebKit setup failed.") }
        enableFeatures(on: prefs)

        // Scripts run at document start, main frame only, before Luna's own code.
        // alloc + init through the runtime: init consumes the alloc'd object and returns it +1 (or nil), so
        // the result is Unmanaged and taken retained; typing it as a plain object would leak it.
        let content = unsafeBitCast(controller, to: UserContentShim.self)
        typealias ScriptInit = @convention(c) (AnyObject, Selector, NSString, Int, Bool) -> Unmanaged<AnyObject>?
        let makeScript = unsafeBitCast(scriptClass.instanceMethod(for: scriptSel), to: ScriptInit.self)
        var sources = [Self.chromeShim, RTCBridge.capabilitiesScript(), Self.resource("rtc-polyfill"), Self.resource("gamepad-polyfill"),
                       Self.resource("text-input"), Self.resource("recent-games")]
        #if DEBUG
        sources.insert(Self.consoleHook, at: 0)  // page console -> dev log; debug builds only
        #endif
        for source in sources {
            guard let alloc = scriptClass.perform(allocSel)?.takeUnretainedValue(),
                  let script = makeScript(alloc, scriptSel, source as NSString, 0, true)?.takeRetainedValue() else {
                Log.write("WKUserScript init failed"); continue
            }
            content.addUserScript(script)
        }
        content.addHandler(handler, name: "rtc")
        content.addHandler(handler, name: "log")
        content.addHandler(handler, name: "prompt")
        content.addHandler(handler, name: "recent")

        // Dev switch: Caches/fresh-profile.txt gives a throwaway, signed-out profile (saved login untouched).
        let fresh = FileManager.default.fileExists(atPath: devFolder.appendingPathComponent("fresh-profile.txt").path)
        if fresh, let storeClass = NSClassFromString("WKWebsiteDataStore") as? NSObject.Type,
           let store = storeClass.perform(NSSelectorFromString("nonPersistentDataStore"))?.takeUnretainedValue() {
            config.setValue(store, forKey: "websiteDataStore")
            Log.write("fresh profile: non-persistent website data")
        }

        typealias InitFn = @convention(c) (AnyObject, Selector, CGRect, AnyObject) -> Unmanaged<UIView>?
        guard let alloc = webClass.perform(allocSel)?.takeUnretainedValue(),
              let web = unsafeBitCast(webClass.instanceMethod(for: webSel), to: InitFn.self)(alloc, webSel, view.bounds, config)?.takeRetainedValue()
        else { return fail("Couldn't create the web view.") }
        web.setValue(chromeUA, forKey: "customUserAgent")
        web.setValue(true, forKey: "inspectable")  // Safari > Develop > Simulator
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // Transparent so the native video layer underneath shows through the player page.
        web.isOpaque = false
        web.backgroundColor = .clear
        (web.value(forKey: "scrollView") as? UIScrollView)?.backgroundColor = .clear
        view.addSubview(web)
        self.web = web

        let shim = unsafeBitCast(web, to: WebViewShim.self)
        bridge = RTCBridge(videoHost: view) { js in shim.evaluate(js, completionHandler: nil) }
        handler.onRTC = { [weak self] in self?.bridge?.handle($0) }
        handler.onPrompt = { [weak self] in self?.showPrompt($0, host: $1) }
        handler.onRecent = RecentGamesStore.update
        evaluate = { js in shim.evaluate(js, completionHandler: nil) }
        pads = GamepadBridge { js in shim.evaluate(js, completionHandler: nil) }
        // WKWebView eats remote/arrow presses before the view controller sees them; gesture recognizers see them first.
        for (type, _) in Self.pressMap {
            let tap = UITapGestureRecognizer(target: self, action: #selector(pressed(_:)))
            tap.allowedPressTypes = [NSNumber(value: type.rawValue)]
            tap.allowedTouchTypes = []
            view.addGestureRecognizer(tap)
        }

        importCookies(into: config, skip: fresh) { [weak self] in
            // Dev switch: Caches/start-url.txt overrides the start page.
            let start = (try? String(contentsOf: devFolder.appendingPathComponent("start-url.txt"), encoding: .utf8))
                .flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0.scheme == "https" ? $0 : nil }
            // A Top Shelf game picked on a cold launch opens once Luna's home page is up (see openInLuna).
            _ = shim.load(URLRequest(url: start ?? URL(string: "https://luna.amazon.co.uk/")!))
            Launch.open = { [weak self] in self?.openInLuna($0) }
            if let game = Launch.pending { Launch.pending = nil; self?.openInLuna(game) }
        }
        #if DEBUG
        cmdTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.runCommandFile() }
        #endif
    }

    /// Something the app can't work without is missing: say so instead of showing a black screen.
    private func fail(_ text: String) {
        Log.write("fatal: \(text)")
        let label = UILabel(frame: view.bounds.insetBy(dx: 80, dy: 80))
        label.text = text
        label.textColor = .white
        label.textAlignment = .center
        label.numberOfLines = 0
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(label)
    }

    /// Opens a Luna game page through recent-games.js (an in-app route change). Retries every 0.5 s for up to
    /// a minute while the page loads, shows the profile picker, or is on sign-in; a newer pick cancels this one.
    private var openGeneration = 0
    private func openInLuna(_ url: URL) {
        openGeneration += 1
        tryOpen(url, generation: openGeneration, attempt: 0)
    }
    private func tryOpen(_ url: URL, generation: Int, attempt: Int) {
        guard generation == openGeneration, let web else { return }
        guard attempt < 120 else { return Log.write("open: gave up on \(url.path)") }
        unsafeBitCast(web, to: WebViewShim.self).evaluate("window.__lunaOpen ? __lunaOpen(\(RTCBridge.json(url.path))) : false") { [weak self] result, _ in
            if result as? Bool == true { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.tryOpen(url, generation: generation, attempt: attempt + 1) }
        }
    }

    /// tvOS text entry for a web text field (see text-input.js). The system screen supports typing from an
    /// iPhone and password/one-time-code AutoFill, so sign-in needs no on-screen typing with the remote.
    private func showPrompt(_ m: [String: Any], host: String) {
        guard let id = m["id"] as? Int else { return }
        // Only straight after the user pressed Select, so a page can't pop a password box by itself.
        guard presentedViewController == nil, let pads, CACurrentMediaTime() - pads.lastSelect < 2 else {
            Log.write("prompt: refused (no recent Select, or a prompt is already up)")
            return (evaluate ?? { _ in })("window.__lunaPromptDone && __lunaPromptDone(\(id), null)")
        }
        let type = m["type"] as? String ?? "text"
        let autocomplete = m["autocomplete"] as? String ?? ""
        let label = (m["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (type == "password" ? "Password" : "Enter text")
        let alert = UIAlertController(title: String(label.prefix(80)), message: host.isEmpty ? nil : host, preferredStyle: .alert)
        alert.addTextField { f in
            f.text = m["value"] as? String
            f.autocapitalizationType = .none
            f.autocorrectionType = .no
            f.isSecureTextEntry = type == "password"
            if type == "password" { f.textContentType = .password }
            if type == "email" || autocomplete.contains("username") || autocomplete.contains("email") {
                f.keyboardType = .emailAddress
                f.textContentType = .username
            }
            if autocomplete.contains("one-time-code") { f.keyboardType = .numberPad; f.textContentType = .oneTimeCode }
            else if type == "tel" || type == "number" { f.keyboardType = .numberPad }
        }
        let finish: (String?) -> Void = { [weak self] value in
            self?.setPromptMode(false)
            self?.evaluate?("window.__lunaPromptDone && __lunaPromptDone(\(id), \(value.map(RTCBridge.json) ?? "null"))")
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in finish(nil) })
        alert.addAction(UIAlertAction(title: "Done", style: .default) { [weak alert] _ in finish(alert?.textFields?.first?.text ?? "") })
        setPromptMode(true)
        present(alert, animated: true) {
            // Dev hook: Caches/prompt-answer.txt answers the next prompt automatically (testing without typing).
            let file = devFolder.appendingPathComponent("prompt-answer.txt")
            guard let answer = try? String(contentsOf: file, encoding: .utf8) else { return }
            try? FileManager.default.removeItem(at: file)
            alert.textFields?.first?.text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            alert.dismiss(animated: true) { finish(alert.textFields?.first?.text ?? "") }
        }
    }

    /// While the text screen is up, controller input must drive it (not the page), and Back must not leave the app.
    private func setPromptMode(_ on: Bool) {
        controllerUserInteractionEnabled = on
        pads?.suspended = on
        if !on { web?.becomeFirstResponder() }  // the page's :focus styling needs it back
    }

    // The page only matches :focus (Luna's highlight CSS) while the web view holds focus.
    override var preferredFocusEnvironments: [UIFocusEnvironment] { web.map { [$0] } ?? [] }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        let ok = web?.becomeFirstResponder() ?? false
        Log.write("web first responder: \(ok)")
    }

    /// Siri Remote / simulator arrow keys arrive as UIKit presses; turn them into standard-gamepad buttons.
    /// Not calling super for Menu keeps Back from leaving the app (TV button still goes home).
    private static let pressMap: [UIPress.PressType: Int] = [.select: 0, .menu: 1, .playPause: 16,
                                                             .upArrow: 12, .downArrow: 13, .leftArrow: 14, .rightArrow: 15]
    /// On a real Apple TV the Siri Remote is also a GameController micro gamepad, which GamepadBridge reads;
    /// UIKit presses and taps would then repeat it (a second Play/Pause closes the overlay the first opened).
    /// The simulator's remote is a keyboard, so there UIKit stays in use.
    private var remoteIsController: Bool { GCController.controllers().contains { $0.extendedGamepad == nil && $0.microGamepad != nil } }
    private func route(_ presses: Set<UIPress>, down: Bool) -> Set<UIPress> {
        var rest = Set<UIPress>()
        let viaController = remoteIsController
        for p in presses {
            // Simulator remote Back = Escape, which reaches UIKit but not GCKeyboard.
            let i = Self.pressMap[p.type] ?? (p.key?.keyCode == .keyboardEscape ? 1 : nil)
            guard let i, let pads else {
                if down { Log.write("press: unmapped type \(p.type.rawValue) key=\(p.key?.keyCode.rawValue ?? -1)") }
                rest.insert(p); continue
            }
            if !viaController { pads.setHeld(i, down, source: "uikit") }  // consumed either way, so Back never exits
        }
        return rest
    }
    /// Taps fire on release, so send a short press-and-release.
    @objc private func pressed(_ tap: UITapGestureRecognizer) {
        guard let raw = tap.allowedPressTypes.first?.intValue, let type = UIPress.PressType(rawValue: raw),
              let i = Self.pressMap[type], let pads, !remoteIsController else { return }
        pads.setHeld(i, true, source: "tap")
        pads.setHeld(i, false, source: "tap")  // released after the 100 ms minimum hold
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = route(presses, down: true); if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = route(presses, down: false); if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = route(presses, down: false); if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
    }

    /// Dev remote control: the Mac drops JS into Caches/cmd.js; the result lands in Caches/out.txt.
    private func runCommandFile() {
        let cmd = devFolder.appendingPathComponent("cmd.js")
        guard let js = try? String(contentsOf: cmd, encoding: .utf8), let web else { return }
        try? FileManager.default.removeItem(at: cmd)
        unsafeBitCast(web, to: WebViewShim.self).evaluate(js) { result, error in
            let text = error.map { "ERROR: \($0)" } ?? String(describing: result ?? "undefined")
            try? text.write(to: devFolder.appendingPathComponent("out.txt"), atomically: true, encoding: .utf8)
        }
    }

    /// Session cookies copied from a signed-in desktop browser (Caches/cookies.json), so the
    /// prototype skips Amazon sign-in. shortcut: no on-TV sign-in yet; add one before real use.
    private func importCookies(into config: NSObject, skip: Bool, then done: @escaping () -> Void) {
        let file = devFolder.appendingPathComponent("cookies.json")
        guard !skip, let data = try? Data(contentsOf: file),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let store = (config.value(forKey: "websiteDataStore") as? NSObject)?.value(forKey: "httpCookieStore") else { return done() }
        let cookies = list.compactMap { c -> HTTPCookie? in
            var p: [HTTPCookiePropertyKey: Any] = [.name: c["name"] ?? "", .value: c["value"] ?? "",
                                                  .domain: c["domain"] ?? "", .path: c["path"] ?? "/"]
            if c["secure"] as? Bool == true { p[.secure] = "TRUE" }
            if c["httpOnly"] as? Bool == true { p[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }  // keep it out of page JS
            if let exp = c["expires"] as? Double, exp > 0 { p[.expires] = Date(timeIntervalSince1970: exp) }
            return HTTPCookie(properties: p)
        }
        let shim = unsafeBitCast(store as AnyObject, to: CookieStoreShim.self)
        let group = DispatchGroup()
        for c in cookies { group.enter(); shim.setCookie(c) { group.leave() } }
        group.notify(queue: .main) { Log.write("imported \(cookies.count) cookies"); done() }
    }

    /// WebKit's internal feature flags; Gamepad is the one Luna needs and tvOS leaves partly off.
    private func enableFeatures(on prefs: NSObject) {
        let sel = NSSelectorFromString("_setEnabled:forFeature:"), featuresSel = NSSelectorFromString("_features")
        guard let prefsClass = NSClassFromString("WKPreferences") as? NSObject.Type, prefsClass.responds(to: featuresSel), prefs.responds(to: sel),
              let all = prefsClass.perform(featuresSel)?.takeUnretainedValue() as? [NSObject] else { return Log.write("WebKit feature flags unavailable") }
        typealias SetFn = @convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void
        let set = unsafeBitCast(prefs.method(for: sel), to: SetFn.self)
        for f in all where ((f.value(forKey: "key") as? String) ?? "").hasPrefix("Gamepad") { set(prefs, sel, true, f) }
    }

    private static func resource(_ name: String) -> String {
        Bundle.main.url(forResource: name, withExtension: "js").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    }

    private static let consoleHook = """
    (() => {
      const send = (lvl, args) => { try { window.webkit.messageHandlers.log.postMessage(lvl + ' ' + args.map(a => {
        try { return a instanceof Error ? a.stack || String(a) : typeof a === 'object' ? JSON.stringify(a).slice(0, 500) : String(a); } catch (e) { return String(a); }
      }).join(' ')); } catch (e) {} };
      for (const lvl of ['error', 'warn', 'info', 'log']) { const f = console[lvl]; console[lvl] = (...a) => { send(lvl, a); f.apply(console, a); }; }
      addEventListener('error', e => send('uncaught', [e.message, e.filename + ':' + e.lineno]));
      addEventListener('unhandledrejection', e => send('rejection', [e.reason]));
    })();
    """

    // Luna supports desktop Chrome, so report Chrome consistently, including userAgentData.
    private static let chromeShim = """
    (() => {
      const brands = [{ brand: 'Google Chrome', version: '146' }, { brand: 'Chromium', version: '146' }, { brand: 'Not.A/Brand', version: '24' }];
      Object.defineProperty(Navigator.prototype, 'userAgentData', { configurable: true, get: () => ({ brands, mobile: false, platform: 'macOS',
        getHighEntropyValues: () => Promise.resolve({ brands, mobile: false, platform: 'macOS', platformVersion: '15.0.0', architecture: 'arm', fullVersionList: brands }) }) });
      Object.defineProperty(Navigator.prototype, 'vendor', { configurable: true, get: () => 'Google Inc.' });
      if (!window.chrome) window.chrome = { runtime: {} };
    })();
    """
}

struct LunaView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> ViewController { ViewController() }
    func updateUIViewController(_ vc: ViewController, context: Context) {}
}

@main
struct LunaTVApp: App {
    var body: some Scene { WindowGroup { LunaView().ignoresSafeArea().onOpenURL(perform: Launch.handle) } }
}
