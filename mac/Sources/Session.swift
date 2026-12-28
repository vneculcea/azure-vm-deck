import AppKit
import SwiftUI
import WebKit

/// One Remote Desktop session: the live view, its Bastion tunnel and its place in a tab.
@MainActor final class Session: NSObject, ObservableObject, Identifiable, @preconcurrency RDPViewDelegate {
    let id = UUID()
    let vm: VM, login: Login, bastion: Bastion?
    let view: any RemoteScreen
    var isConsole: Bool { view is ConsoleView }
    unowned let app: AppModel
    var addr: String, port: Int
    var creds: (user: String, password: String)?
    @Published var status = "Connecting..."
    @Published var state: RDPState = .idle
    @Published var failed = false
    @Published var thumb: NSImage?
    @Published var window: NSWindow?      // set while the session is in its own window
    private var tunnel: Process?, tunnelReady = false, tunnelTries = 0, tunnelLog = "", closing = false

    init(app: AppModel, vm: VM, login: Login, addr: String, port: Int, creds: (user: String, password: String)?, bastion: Bastion?) {
        self.app = app; self.vm = vm; self.login = login; self.addr = addr; self.port = port; self.creds = creds; self.bastion = bastion
        let r = RDPView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800)); view = r
        super.init()
        r.delegate = self
    }
    /// The screen of a VM on this Mac.
    init(app: AppModel, console vm: VM) {
        self.app = app; self.vm = vm; login = Login(Auth: .Other); addr = ""; port = 0; bastion = nil
        let c = ConsoleView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800)); view = c
        super.init()
        c.onState = { [weak self] s, m in MainActor.assumeIsolated { self?.changed(s, m, false) } }
        c.onFullScreen = { [weak self] in MainActor.assumeIsolated { self?.toggleFullScreen() } }
    }
    var title: String { bastion == nil ? vm.name : "\(vm.name) (Bastion)" }

    func start() {
        failed = false; closing = false
        if let c = view as? ConsoleView, let l = vm.local { c.connect(path: l.screen); return }
        if bastion != nil && tunnel?.isRunning != true { openTunnel() } else { connect() }
    }
    private func connect() {
        let c = RDPConfig()
        c.host = addr; c.port = Int32(port)
        if login.Auth == .Entra { c.entraDeviceName = vm.comp; if !login.User.isEmpty { c.username = login.User } }
        else if let k = creds {
            var user = k.user, domain: String?
            if let i = user.firstIndex(of: "\\") { domain = String(user[..<i]); user = String(user[user.index(after: i)...]) }
            else if login.Auth == .Local && vm.os != "Linux" && !user.contains("@") { domain = "." }
            c.username = user; c.domain = domain; c.password = k.password
        }
        app.log("Connecting to \(vm.name) (\(addr):\(port))...")
        (view as? RDPView)?.connect(c)
    }

    private func openTunnel() {
        guard let b = bastion else { return }
        port = Net.freePort(); addr = "127.0.0.1"; tunnelReady = false; tunnelLog = ""
        state = .connecting; status = "Opening a tunnel through Azure Bastion '\(b.name)'..."
        app.log("Opening a tunnel to \(vm.name) through Azure Bastion \(b.name) (local port \(port))...")
        let args = ["network", "bastion", "tunnel", "--name", b.name, "--resource-group", b.rg, "--subscription", b.sub, "--target-resource-id", vm.resourceId, "--resource-port", "3389", "--port", "\(port)"]
        var me: Process?
        do {
            me = try Az.start(args, onText: { [weak self] t in
                MainActor.assumeIsolated {
                    guard let self, self.tunnel === me else { return }
                    self.tunnelLog = String((self.tunnelLog + t).suffix(4000))
                    if !self.tunnelReady && self.tunnelLog.contains("Tunnel is ready") { self.tunnelReady = true; self.tunnelTries = 0; self.connect() }
                }
            }, onExit: { [weak self] _ in
                MainActor.assumeIsolated { guard let self, self.tunnel === me else { return }; self.tunnel = nil; if !self.tunnelReady { self.tunnelFailed() } }
            })
            tunnel = me
            DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in
                guard let self, self.tunnel === me, !self.tunnelReady else { return }
                self.stopTunnel(); self.tunnelFailed()
            }
        } catch { tunnelLog = error.localizedDescription; tunnelFailed() }
    }
    private func tunnelFailed() {
        if closing { return }
        let tail = tunnelLog.split(whereSeparator: \.isNewline).suffix(3).joined(separator: " ")
        state = .disconnected; failed = true
        status = "Bastion tunnel failed: " + (tail.isEmpty ? "it didn't open in time." : tail)
        app.log("\(vm.name): \(status)")
    }
    private func stopTunnel() { let t = tunnel; tunnel = nil; if t?.isRunning == true { t?.terminate() } }

    func reconnect() {
        if isConsole {
            if state == .connected || state == .connecting { return }
            if let l = vm.local, !app.localRunning.contains(l.id) { app.startLocal(l.id, open: true) } else { start() }
            return
        }
        if login.Auth != .Entra && creds == nil {
            app.askCreds(vm, login) { [weak self] k in self?.creds = k; self?.start() }
        } else { start() }
    }
    func close() { closing = true; view.disconnect(); stopTunnel(); closeWindow(); app.remove(self) }
    func shutdown() { closing = true; view.disconnect(); stopTunnel() }

    // MARK: Own window and full screen

    func popOut(fullScreen: Bool) {
        if let w = window { if w.styleMask.contains(.fullScreen) != fullScreen { w.toggleFullScreen(nil) }; w.makeKeyAndOrderFront(nil); return }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = "\(vm.name) - VM Deck"; w.isReleasedWhenClosed = false; w.collectionBehavior = [.fullScreenPrimary]; w.delegate = self
        window = w      // before the move, so the tab lets go of the view
        view.removeFromSuperview()
        view.frame = w.contentView!.bounds; view.autoresizingMask = [.width, .height]
        w.contentView!.addSubview(view)
        w.center(); w.makeKeyAndOrderFront(nil); w.makeFirstResponder(view)
        if fullScreen {
            w.toggleFullScreen(nil)
            app.log("\(vm.name) is full screen. Press Control+Option+Return, or move the pointer to the top of the screen, to come back.")
        }
    }
    func closeWindow() { guard let w = window else { return }; window = nil; w.delegate = nil; view.removeFromSuperview(); w.close() }

    // MARK: RDPViewDelegate

    func rdpView(_ view: RDPView, stateChanged s: RDPState, message: String, authFailed: Bool) { changed(s, message, authFailed) }
    private func changed(_ s: RDPState, _ message: String, _ authFailed: Bool) {
        state = s
        switch s {
        case .connected: status = "Connected"; failed = false; tunnelTries = -1; app.log("Connected to \(vm.name).")
        case .disconnected:
            if closing { return }
            // az reports the tunnel as ready just before it accepts connections, so give it a few tries
            if tunnelReady, tunnelTries >= 0, tunnelTries < 4, tunnel?.isRunning == true, message.contains("didn't answer") {
                tunnelTries += 1; state = .connecting; status = "Waiting for the Bastion tunnel..."
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in if let s = self, !s.closing { s.connect() } }
                return
            }
            if authFailed && login.Auth != .Entra { Keychain.remove(vm.id); creds = nil }
            status = "Disconnected: \(message)"; failed = true
            app.log("\(vm.name): disconnected - \(message)")
        default: status = message
        }
    }
    func rdpView(_ view: RDPView, verifyCertificate fp: String, subject: String, issuer: String, reply: @escaping (Bool) -> Void) {
        let old = app.trusted[vm.id]
        if old == fp { reply(true); return }
        let a = NSAlert()
        a.alertStyle = old == nil ? .informational : .warning
        a.messageText = old == nil ? "Trust \(vm.name)?" : "The certificate of \(vm.name) has changed"
        a.informativeText = (old == nil
            ? "This is the first connection to this computer from this Mac. Azure VMs normally use a certificate they made themselves, so it can't be checked automatically."
            : "This happens if the VM was rebuilt or its certificate was renewed. If you didn't expect it, someone may be intercepting the connection.")
            + "\n\nCertificate: \(subject)\nFingerprint: \(fp)"
        a.addButton(withTitle: old == nil ? "Trust and Connect" : "Connect Anyway"); a.addButton(withTitle: "Cancel")
        if old != nil { a.buttons[0].keyEquivalent = ""; a.buttons[1].keyEquivalent = "\r" }
        let ok = a.runModal() == .alertFirstButtonReturn
        if ok { app.trusted[vm.id] = fp; Store.save("trusted-certificates.json", app.trusted) }
        reply(ok)
    }
    func rdpView(_ view: RDPView, signInAt url: URL, reply: @escaping (String?) -> Void) {
        SignInWindow.show(url: url, title: "Sign in to \(vm.name)", reply: reply)
    }
    func rdpViewToggleFullScreen(_ view: RDPView) { toggleFullScreen() }
    private func toggleFullScreen() { if window != nil { closeWindow() } else { popOut(fullScreen: true) } }
}
extension Session: NSWindowDelegate {
    // Closing the window, or leaving full screen, puts the session back in its tab
    func windowWillClose(_ n: Notification) { closeWindow() }
    func windowDidExitFullScreen(_ n: Notification) { closeWindow() }
}

/// Microsoft sign-in page for Entra ID sessions.
@MainActor final class SignInWindow: NSObject, WKNavigationDelegate, NSWindowDelegate {
    private static var open: [SignInWindow] = []
    private let window: NSWindow, web = WKWebView(frame: .zero)
    private var reply: ((String?) -> Void)?

    static func show(url: URL, title: String, reply: @escaping (String?) -> Void) {
        let w = SignInWindow(title: title, reply: reply)
        open.append(w); w.web.load(URLRequest(url: url))
    }
    private init(title: String, reply: @escaping (String?) -> Void) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 680), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        self.reply = reply
        super.init()
        window.title = title; window.isReleasedWhenClosed = false; window.delegate = self; window.contentView = web
        web.navigationDelegate = self
        window.center(); window.makeKeyAndOrderFront(nil)
    }
    private func finish(_ s: String?) {
        guard let r = reply else { return }
        reply = nil; window.delegate = nil; window.close(); r(s)
        Self.open.removeAll { $0 === self }
    }
    func windowWillClose(_ n: Notification) { finish(nil) }
    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard a.targetFrame?.isMainFrame != false, let u = a.request.url else { decisionHandler(.allow); return }
        let q = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let isRedirect = u.scheme == "ms-appx-web" || u.path.hasSuffix("/oauth2/nativeclient")
        if isRedirect && q.contains(where: { $0.name == "code" || $0.name == "error" }) {
            decisionHandler(.cancel); finish(u.absoluteString)
        } else { decisionHandler(.allow) }
    }
}
