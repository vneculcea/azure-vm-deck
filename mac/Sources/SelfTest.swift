#if TESTING
import AppKit
import SwiftUI

/// Drives the real app against a fake az and a local RDP server. Compiled only with TESTING=1.
@MainActor enum SelfTest {
    static var fails = 0
    static let out = ProcessInfo.processInfo.environment["AZVMDECK_SHOTS"] ?? NSTemporaryDirectory()
    static func check(_ n: String, _ ok: Bool, _ extra: String = "") { print(ok ? "PASS" : "FAIL", n, extra); if !ok { fails += 1 }; fflush(stdout) }
    static func wait(_ s: Double, _ c: @escaping () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(s)
        while Date() < end { if c() { return true }; try? await Task.sleep(for: .milliseconds(50)) }
        return c()
    }
    static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
    /// Captures one of this app's own windows.
    static func shot(_ name: String, _ w: NSWindow? = nil) {
        guard let w = w ?? NSApp.windows.first(where: { $0.title == "VM Deck" }) else { print("no window"); return }
        typealias F = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return }
        let img = unsafeBitCast(p, to: F.self)(.null, 8, UInt32(w.windowNumber), 1 | 16)?.takeRetainedValue()
        if let img { try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(out)/\(name).png")) } else { print("no image for", name) }
    }
    static var alerts: [String] = []
    static var press: [Int] = []      // which button to press on the next alerts
    static func run(_ app: AppModel) {
        let t = Timer(timeInterval: 0.3, repeats: true) { _ in MainActor.assumeIsolated {
            guard let w = NSApp.modalWindow, w.isVisible, let c = w.contentView else { return }
            func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
            let texts = all(c).compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: " | ")
            alerts.append(texts); shot("alert\(alerts.count)", w)
            let i = press.isEmpty ? 0 : press.removeFirst()
            NSApp.stopModal(withCode: NSApplication.ModalResponse(rawValue: 1000 + i)); w.orderOut(nil)
        } }
        RunLoop.main.add(t, forMode: .common)
        Task { await steps(app); print(fails == 0 ? "ALL PASSED" : "\(fails) FAILED"); app.sessions.forEach { $0.shutdown() }; Keychain.remove(app.vms.first { $0.name == "dc01" }?.id ?? ""); fflush(stdout); exit(fails == 0 ? 0 : 1) }
    }
    /// Runs a real VM with the built-in engine, up to the first page of Windows setup.
    static func localSteps(_ app: AppModel) async {
        app.present(.newLocal); await pause(1); if let w = NSApp.windows.first(where: { $0.isSheet }) { shot("sheet-newlocal", w) }; app.sheet = nil; await pause(0.5)
        var l = LocalVM(); l.name = "Test, \"VM\""; l.iso = NewLocalSheet.findISO(windows: true); l.cpu = 4; l.memoryGB = 4
        check("finds the installer in Downloads", l.iso.hasSuffix(".iso")); check("engine inside the app", Engine.available)
        app.createLocal(l, start: true)
        _ = await wait(15) { app.sessions.first?.state == .connected }
        guard let s = app.sessions.first, let v = app.localVMs.first else { check("starts in a tab", false, app.activity.suffix(3).joined(separator: " / ")); return }
        check("starts in a tab", s.state == .connected && s.isConsole && v.running, s.status)
        func colour(_ x: CGFloat, _ y: CGFloat) -> NSColor? { (s.view.snapshot()?.cgImage(forProposedRect: nil, context: nil, hints: nil)).flatMap { NSBitmapImageRep(cgImage: $0) }.flatMap { $0.colorAt(x: Int(x * CGFloat($0.pixelsWide)), y: Int(y * CGFloat($0.pixelsHigh))) } }
        let up = await wait(45) { (colour(0.5, 0.7)?.brightnessComponent ?? 0) > 0.95 && (colour(0.01, 0.5)?.blueComponent ?? 0) > 0.2 }
        check("Windows setup appears without pressing anything", up); await pause(1.5); shot("local-setup")
        func click(_ x: CGFloat, _ y: CGFloat) {
            let i = s.view.snapshot()!.size, b = s.view.bounds, k = min(b.width / i.width, b.height / i.height)
            let p = NSPoint(x: (b.width - i.width * k) / 2 + x * i.width * k, y: (b.height - i.height * k) / 2 + (1 - y) * i.height * k)
            for t in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                let e = NSEvent.mouseEvent(with: t, location: s.view.convert(p, to: nil), modifierFlags: [], timestamp: 0, windowNumber: s.view.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                switch t { case .mouseMoved: s.view.mouseMoved(with: e); case .leftMouseDown: s.view.mouseDown(with: e); default: s.view.mouseUp(with: e) }
            }
        }
        click(0.827, 0.893); await pause(2.5); shot("local-click")
        for t in [NSEvent.EventType.keyDown, .keyUp] { let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: s.view.window!.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!; t == .keyDown ? s.view.keyDown(with: e) : s.view.keyUp(with: e) }
        await pause(2.5); shot("local-key")
        check("not mistaken for ready Remote Desktop", await !Engine.rdpAnswers(app.locals[0].port))
        s.popOut(fullScreen: false); await pause(1); check("own window", s.view.window === s.window && s.state == .connected); s.closeWindow(); await pause(0.7)
        s.close(); await pause(3.5); check("closing the tab leaves the VM running", app.localVMs[0].running && app.sessions.isEmpty)
        app.connect(app.localVMs[0]); _ = await wait(8) { app.sessions.first?.state == .connected }; check("reopens the same screen", app.sessions.first?.state == .connected)
        app.tab = .vms; app.selection = [v.id]; await pause(0.7); shot("local-list")
        app.deleteLocal([app.localVMs[0]]); check("won't delete a running VM", app.locals.count == 1)
        app.forceOff([app.localVMs[0]]); _ = await wait(8) { !app.localVMs[0].running && app.sessions.first?.failed == true }
        check("force off", !app.localVMs[0].running && app.sessions.first?.failed == true, app.sessions.first?.status ?? "")
        let dir = app.locals[0].dir; app.deleteLocal([app.localVMs[0]]); check("delete moves it to the Trash", app.locals.isEmpty && !FileManager.default.fileExists(atPath: dir.path) && app.sessions.isEmpty)
    }
    static func steps(_ app: AppModel) async {
        if ProcessInfo.processInfo.environment["AZVMDECK_LOCALTEST"] != nil { await localSteps(app); return }
        _ = await wait(10) { !app.loading && !app.vms.isEmpty }
        check("list loads 3 VMs", app.vms.count == 3)
        check("failed subscription reported", app.activity.contains { $0.contains("Broken Sub") && $0.contains("AADSTS50076") })
        let dc = app.vms.first { $0.name == "dc01" }!, w11 = app.vms.first { $0.name == "win11-a" }!, lin = app.vms.first { $0.name == "web-linux" }!
        check("default sign-in", dc.defaultLogin.Auth == .Local && w11.defaultLogin.Auth == .Entra && lin.defaultLogin.Auth == .SSH)
        check("first private IP, name fallback, sub id", w11.priv == "10.0.0.5" && lin.comp == "web-linux" && dc.sub == "s1")
        app.toggleFav(w11.id); check("favourites first", app.rows.first?.id == w11.id)
        app.search = "rg-web"; check("search", app.rows.map(\.name) == ["web-linux"]); app.search = ""
        app.saveComputer({ var c = Computer(); c.name = "Office PC"; c.address = "127.0.0.1"; c.port = 3389; return c }())
        check("other computers last", app.rows.last?.name == "Office PC")
        app.selection = [dc.id]; await pause(0.6); shot("list")

        for (n, s) in [("accounts", Sheet.accounts), ("settings", .settings(w11)), ("computer", .computer(nil)), ("ssh", .ssh(lin, Login(Auth: .SSH), done: { _ in }))] {
            app.sheet = s; await pause(0.9)
            if let w = NSApp.windows.first(where: { $0.isSheet }) { shot("sheet-\(n)", w) } else { check("sheet \(n)", false) }
            app.sheet = nil; await pause(0.6)
        }

        // Route chooser, then a direct connection with a new certificate
        app.connect(dc)
        _ = await wait(8) { app.sheet != nil }
        guard case .routes(_, let o, let pick) = app.sheet else { check("route chooser", false); return }
        check("chooser: Bastion through peered network + public IP", o[0].ok && o[1].ok && !o[2].ok, "\(o.map(\.ok))")
        await pause(0.8); if let w = NSApp.windows.first(where: { $0.isSheet }) { shot("sheet-routes", w) }
        app.sheet = nil; await pause(0.5)
        pick(.Direct, false); _ = await wait(3) { app.sheet != nil }
        guard case .creds(_, _, _, let signIn) = app.sheet else { check("credentials asked", false); return }
        await pause(0.8); if let w = NSApp.windows.first(where: { $0.isSheet }) { shot("sheet-creds", w) }
        check("keychain", Keychain.set(dc.id, user: "labadmin", password: "x'\"y") && Keychain.get(dc.id)?.password == "x'\"y")
        app.sheet = nil; await pause(0.5)
        signIn(("labadmin", "pw"))
        _ = await wait(15) { app.sessions.first?.state == .connected }
        let s = app.sessions[0]
        check("RDP connects", s.state == .connected, s.status)
        check("certificate asked once and saved", alerts.count == 1 && app.trusted[dc.id]?.isEmpty == false, alerts.first ?? "")
        _ = await wait(5) { s.view.snapshot() != nil }
        await pause(1); shot("session")
        print("remote size", (s.view as! RDPView).remoteSize, "view", s.view.bounds.size)
        func mouse(_ x: CGFloat, _ y: CGFloat) { let e = NSEvent.mouseEvent(with: .mouseMoved, location: s.view.convert(NSPoint(x: x, y: y), to: nil), modifierFlags: [], timestamp: 0, windowNumber: s.view.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!; s.view.mouseMoved(with: e) }
        func key(_ code: UInt16, _ ch: String) { for t in [NSEvent.EventType.keyDown, .keyUp] { let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: s.view.window!.windowNumber, context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: code)!; t == .keyDown ? s.view.keyDown(with: e) : s.view.keyUp(with: e) } }
        for i in 0..<6 { mouse(200 + CGFloat(i) * 120, 300); await pause(0.1) }
        await pause(0.4); shot("session-mouse")
        s.view.typeText("héllo"); key(5, "g")
        check("G key reaches the server (it switches to 800x600)", await wait(5) { _ = s.view.snapshot(); return (s.view as! RDPView).remoteSize == NSSize(width: 800, height: 600) }, "\((s.view as! RDPView).remoteSize)")
        await pause(0.5); shot("session-800")

        // Side by side, through the Bastion tunnel; credentials come from the keychain
        app.sideBySide = true
        var viaB = Login(Auth: .Local); viaB.Route = .Bastion; app.saveLogin(dc, viaB)
        app.connect(dc)
        _ = await wait(20) { app.sessions.count == 2 && app.sessions[1].state == .connected }
        check("second session through Bastion tunnel", app.sessions.count == 2 && app.sessions[1].state == .connected, app.sessions.last?.status ?? "")
        check("same tab, no new certificate prompt", app.workspaces.count == 1 && alerts.count == 1, "\(alerts.count)")
        let office = app.others[0]; Keychain.set(office.id, user: "me", password: "pw"); app.connect(office)
        _ = await wait(15) { app.sessions.count == 3 && app.sessions[2].state == .connected }
        Keychain.remove(office.id)
        check("new computer has its own certificate prompt", alerts.count == 2)
        check("three connected", app.sessions.filter { $0.state == .connected }.count == 3)
        await pause(1.5); shot("tiles")
        app.workspaces[0].focused = app.sessions[1].id; await pause(1); shot("focus"); app.workspaces[0].focused = nil
        app.tab = .overview; await pause(2.5); shot("overview")
        check("thumbnails", app.sessions.allSatisfy { $0.thumb != nil })
        app.split(app.workspaces[0]); check("split", app.workspaces.count == 3)
        app.mergeAll(into: app.workspaces[1]); check("merge", app.workspaces.count == 1 && app.sessions.count == 3)
        await pause(1); shot("merged")
        check("still connected after moves", app.sessions.allSatisfy { $0.state == .connected })
        let p = app.sessions[0]; p.popOut(fullScreen: false); await pause(1.2); shot("window", p.window); check("own window", p.window != nil && p.view.window === p.window, "superview \(String(describing: p.view.superview.map { type(of: $0) }))")
        p.window?.performClose(nil); await pause(0.8); check("window closes back into tab", p.window == nil && p.state == .connected && p.view.window != nil)
        p.popOut(fullScreen: true); await pause(3); let fs = p.window?.styleMask.contains(.fullScreen) == true
        p.closeWindow(); await pause(2.5); check("full screen and back", fs && p.window == nil && p.state == .connected && p.view.window != nil)
        app.sessions.forEach { $0.close() }; await pause(1)
        check("closing ends tabs", app.workspaces.isEmpty && app.tab == .vms)

        // Changed certificate: warn, and Cancel must stop the connection
        app.trusted[dc.id] = "00:11"; press = [1]; var direct = Login(Auth: .Local); direct.Route = .Direct; app.saveLogin(dc, direct)
        app.connect(dc); _ = await wait(12) { app.sessions.first?.failed == true }
        check("changed certificate warns; Cancel refuses", alerts.count == 3 && alerts[2].contains("has changed") && app.trusted[dc.id] == "00:11" && app.sessions.first?.state == .disconnected, app.sessions.first?.status ?? "")
        await pause(0.5); shot("failed"); app.sessions.forEach { $0.close() }

        // Unreachable host
        var bad = Login(Auth: .Local); bad.Host = "127.0.0.3"; app.saveLogin(dc, bad); Keychain.set(dc.id, user: "a", password: "b")
        app.connect(dc); _ = await wait(20) { app.sessions.first?.failed == true }
        check("unreachable host explains itself", app.sessions.first?.failed == true, app.sessions.first?.status ?? ""); app.sessions.forEach { $0.close() }

        // Power
        press = [0]; app.connect(w11); check("start offered for a stopped VM", alerts.count == 4 && alerts[3].contains("Start it now"))
        await pause(1.5); app.refresh(); _ = await wait(8) { app.vms.first { $0.name == "win11-a" }?.running == true }
        check("start works and state refreshes", app.vms.first { $0.name == "win11-a" }?.running == true && app.pendingState[w11.id] == nil)
        _ = await wait(4) { app.status.contains("finish starting up") }; check("auto-connect waits for startup", app.activity.contains { $0.contains("finish starting up") })
        press = [1]; app.power("deallocate", "Stop", [w11]); check("stop can be cancelled", app.pendingState[w11.id] == nil && alerts.count == 5)

        // Terminal script quoting
        let script = AppModel.terminalScript("SSH - it's", ["/bin/echo", "a b", "it's", "$(touch /tmp/x)", "`id`"]), f = Store.dir.appendingPathComponent("t.command")
        try? script.write(to: f, atomically: true, encoding: .utf8)
        let pr = Process(), pipe = Pipe(); pr.executableURL = URL(fileURLWithPath: "/bin/zsh"); pr.arguments = [f.path]; pr.environment = ["TERM": "dumb"]; pr.standardOutput = pipe; pr.standardError = FileHandle.nullDevice
        try? pr.run(); let txt = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        check("SSH script quoting", txt.contains("SSH - it's\na b it's $(touch /tmp/x) `id`") && !FileManager.default.fileExists(atPath: f.path), txt.debugDescription)
        app.tab = .activity; await pause(0.6); shot("activity")
    }
}
#endif
