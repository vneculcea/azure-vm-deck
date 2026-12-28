import AppKit
import SwiftUI

@MainActor final class Workspace: ObservableObject, Identifiable {
    let id = UUID()
    @Published var tiles: [Session] = []
    @Published var focused: UUID?
    var title: String { tiles.count == 1 ? tiles[0].vm.name : "\(tiles.count) sessions" }
}

enum Tab: Hashable { case vms, overview, activity, session(UUID) }

struct RouteOption: Identifiable { var route: Route; var name: String; var ok: Bool; var note: String; var id: String { route.rawValue } }

enum Sheet: Identifiable {
    case accounts, about, newLocal
    case settings(VM)
    case computer(Computer?)
    case creds(VM, hint: String, user: String, done: ((user: String, password: String)) -> Void)
    case ssh(VM, Login, done: (Login) -> Void)
    case routes(VM, [RouteOption], done: (Route, Bool) -> Void)
    var id: String {
        switch self {
        case .accounts: return "accounts"; case .about: return "about"; case .newLocal: return "newLocal"
        case .settings(let v): return "set" + v.id; case .computer(let c): return "comp" + (c?.id ?? "new")
        case .creds(let v, _, _, _): return "cred" + v.id; case .ssh(let v, _, _): return "ssh" + v.id; case .routes(let v, _, _): return "route" + v.id
        }
    }
}

@MainActor final class AppModel: ObservableObject {
    static let version = "2.0.0"
    static let repo = "vneculcea/azure-vm-deck"

    @Published var vms: [VM] = []
    @Published var computers: [Computer] = Store.load("computers.json", [])
    @Published var locals: [LocalVM] = Store.load("vms.json", [])
    @Published var localRunning = Set<String>()
    @Published var settings: [String: Login] = Store.load("settings.json", [:])
    @Published var favs = Set(Store.load("favorites.json", [String]()))
    @Published var trusted: [String: String] = Store.load("trusted-certificates.json", [:])
    @Published var selection = Set<String>()
    @Published var search = ""
    @Published var favOnly = false
    @Published var sideBySide = false
    @Published var loading = false
    @Published var status = "Ready"
    @Published var activity: [String] = []
    @Published var pendingState: [String: String] = [:]
    @Published var workspaces: [Workspace] = []
    @Published var tab: Tab = .vms { didSet { if case .session(let id) = tab { lastWorkspace = id } } }
    @Published var sheet: Sheet?
    @Published var loginText: String?          // non-nil while a sign-in is running
    @Published var accounts: [(user: String, count: Int)] = []

    private var sheetQueue: [Sheet] = []
    private var lastWorkspace: UUID?
    private var bastionCache: (at: Date, all: [Bastion])?
    private var fastUntil = Date.distantPast
    private var autoConnect: [String: (until: Date, tryAt: Date?, newWindow: Bool)] = [:]
    private var loginProc: Process?
    private var timers: [Timer] = []
    private var askedSignIn = false

    var sessions: [Session] { workspaces.flatMap(\.tiles) }

    func launch() {
        watchLocals()
        timers = [
            Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.watchLocals() } },
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.watchAutoConnect() } },
            Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.updateThumbs() } },
            Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in MainActor.assumeIsolated { if let s = self, Date() < s.fastUntil { s.refresh() } } }
        ]
        if Az.path == nil {
            log("Azure CLI not found. Install it with: brew install azure-cli")
            alert("The Azure CLI isn't installed", "VM Deck uses it to list and control your VMs. Install it with Homebrew:\n\nbrew install azure-cli\n\nThen reopen the app.")
        } else { refresh() }
    }

    func log(_ m: String) {
        status = m
        activity.append(Date().formatted(date: .omitted, time: .standard) + "  " + m)
        if activity.count > 2000 { activity.removeFirst(500) }
    }
    func alert(_ title: String, _ text: String) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal()
    }
    func confirm(_ title: String, _ text: String, _ ok: String) -> Bool {
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.addButton(withTitle: ok); a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }
    /// Shows one dialog at a time; several VMs can ask at once.
    func present(_ s: Sheet) { if sheet == nil { sheet = s } else { sheetQueue.append(s) } }
    func sheetClosed() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if self.sheet == nil && !self.sheetQueue.isEmpty { self.sheet = self.sheetQueue.removeFirst() } }
    }

    // MARK: List

    var others: [VM] { computers.map(VM.init) }
    func entry(_ id: String) -> VM? { vms.first { $0.id == id } ?? localVMs.first { $0.id == id } ?? others.first { $0.id == id } }
    var selected: [VM] { selection.compactMap(entry).sorted { $0.name < $1.name } }
    var total: Int { vms.count + locals.count + computers.count }
    var rows: [VM] {
        let f = search.trimmingCharacters(in: .whitespaces)
        return (vms + localVMs + others).filter { v in
            (!favOnly || favs.contains(v.id)) &&
            (f.isEmpty || [v.name, v.rg, v.subName, v.user, v.loc, v.os, v.ip].contains { $0.localizedCaseInsensitiveContains(f) })
        }.sorted { a, b in
            func rank(_ v: VM) -> Int { v.other != nil ? 2 : v.local != nil ? 1 : 0 }
            let ka = (favs.contains(a.id) ? 0 : 1, rank(a)), kb = (favs.contains(b.id) ? 0 : 1, rank(b))
            return ka != kb ? ka < kb : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
    func login(_ v: VM) -> Login { settings[v.id] ?? v.defaultLogin }
    func saveLogin(_ v: VM, _ l: Login) { settings[v.id] = l; Store.save("settings.json", settings) }
    func toggleFav(_ id: String) { if favs.remove(id) == nil { favs.insert(id) }; Store.save("favorites.json", favs.sorted()) }

    func refresh() {
        if loading { return }
        loading = true
        log("Loading subscriptions...")
        Task {
            defer { loading = false }
            let subs = await Az.subscriptions()
            var by: [String: Int] = [:]; subs.forEach { by[$0.user, default: 0] += 1 }
            accounts = by.map { ($0.key, $0.value) }.sorted { $0.0 < $1.0 }
            if subs.isEmpty {
                vms = []; log("No Azure subscriptions found. Click Accounts to sign in.")
                if !askedSignIn { askedSignIn = true; present(.accounts) }
                return
            }
            log("Loading VMs from \(subs.count) subscription(s)...")
            var all: [String: VM] = [:], failed: [String] = []
            await withTaskGroup(of: (Subscription, [VM], String?).self) { g in
                for s in subs { g.addTask { let r = await Az.vms(s); return (s, r.vms, r.error) } }
                for await (s, v, e) in g {
                    v.forEach { all[$0.id] = $0 }
                    if let e {
                        failed.append("\(s.name) (\(s.user)): \(e.split(whereSeparator: \.isNewline).first ?? "")")
                        // Keep showing what was known about a subscription that failed this time
                        vms.filter { $0.sub == s.id }.forEach { all[$0.id] = $0 }
                    }
                }
            }
            for (id, _) in pendingState where all[id]?.power != entry(id)?.power { pendingState[id] = nil }
            vms = Array(all.values)
            failed.forEach { log("Could not read " + $0) }
            log("\(vms.count) VM(s) loaded" + (failed.isEmpty ? "." : " (\(failed.count) subscription(s) failed - see Activity)."))
        }
    }

    // MARK: Power

    func power(_ verb: String, _ label: String, _ list: [VM]? = nil) {
        let picked = list ?? selected, local = picked.filter { $0.local != nil }, targets = picked.filter { $0.other == nil && $0.local == nil }
        if targets.count + local.count < picked.count { log("Start, stop and restart don't apply to other computers - they were skipped.") }
        if !local.isEmpty && (verb == "start" || confirm("\(verb == "restart" ? "Restart" : "Shut down") \(local.map(\.name).joined(separator: ", "))?", verb == "restart" ? "This is an immediate restart. Unsaved work in the VM is lost." : "Any open sessions to it will end.", verb == "restart" ? "Restart" : "Shut Down")) { local.forEach { powerLocal(verb, $0) } }
        if targets.isEmpty { if picked.isEmpty { log("Select one or more VMs first.") }; return }
        if verb != "start" && !confirm("\(label) \(targets.map(\.name).joined(separator: ", "))?", "Any open remote sessions to \(targets.count == 1 ? "this VM" : "these VMs") will end.", label) { return }
        for v in targets {
            pendingState[v.id] = "\(label) requested"
            log("\(label) \(v.name)...")
            Task {
                let r = await Az.run(["vm", verb, "--ids", v.resourceId, "--no-wait"])
                if r.ok { log("\(v.name): \(label) accepted by Azure") } else { pendingState[v.id] = nil; log("\(v.name): \(label) failed - \(r.err)") }
            }
        }
        // A restart doesn't change the state Azure reports, so clear its label after a while
        if verb == "restart" { DispatchQueue.main.asyncAfter(deadline: .now() + 60) { targets.forEach { self.pendingState[$0.id] = nil } } }
        fastUntil = Date().addingTimeInterval(300)
    }

    private func watchAutoConnect() {
        for (id, a) in autoConnect {
            guard let v = entry(id) else { continue }
            if Date() > a.until { autoConnect[id] = nil; log("Gave up waiting for \(v.name) to start - connect once it shows running.") }
            else if let t = a.tryAt { if Date() > t { autoConnect[id] = nil; connect(v, newWindow: a.newWindow) } }
            else if v.running {
                autoConnect[id]?.tryAt = Date().addingTimeInterval(45)
                log("\(v.name) is running - waiting for it to finish starting up before connecting...")
            }
        }
    }

    // MARK: Accounts

    func signIn(tenant: String, code: Bool) {
        var args = ["login", "--allow-no-subscriptions", "-o", "none"]
        if !tenant.isEmpty { args += ["--tenant", tenant] }
        if code { args.append("--use-device-code") }
        loginText = code ? "Getting a sign-in code..." : "Finish signing in in your browser."
        var buf = ""
        do {
            loginProc = try Az.start(args, onText: { [weak self] t in
                MainActor.assumeIsolated { buf += t; if code { self?.loginText = buf.replacingOccurrences(of: "WARNING: ", with: "").trimmingCharacters(in: .whitespacesAndNewlines) } }
            }, onExit: { [weak self] rc in
                MainActor.assumeIsolated {
                    guard let self, self.loginProc != nil else { return }
                    self.loginProc = nil; self.loginText = nil
                    if rc == 0 { self.log("Signed in."); if case .accounts = self.sheet { self.sheet = nil }; self.bastionCache = nil; self.refresh() }
                    else { self.log("Sign-in did not finish: " + buf); self.alert("Sign-in did not finish", String(buf.suffix(800))) }
                }
            })
        } catch { loginText = nil; log("Could not start az: \(error.localizedDescription)") }
    }
    func cancelSignIn() { let p = loginProc; loginProc = nil; loginText = nil; p?.terminate() }
    func signOut(_ user: String) {
        Task { let r = await Az.run(["logout", "--username", user]); log(r.ok ? "Signed out \(user)" : r.err); bastionCache = nil; askedSignIn = true; refresh() }
    }

    // MARK: Connecting

    func connectSelected(newWindow: Bool = false, ask: Bool = false) {
        if selection.isEmpty { log("Select a VM to connect to."); return }
        selected.forEach { connect($0, newWindow: newWindow, ask: ask) }
    }

    func connect(_ v: VM, newWindow: Bool = false, ask: Bool = false) {
        if v.other != nil { connectOther(v, newWindow); return }
        if v.local != nil { connectLocal(v, newWindow); return }
        if !v.running {
            if confirm("\(v.name) is \(v.state)", "Start it now? VM Deck will connect automatically when it's ready.", "Start and Connect") {
                power("start", "Start", [v])
                autoConnect[v.id] = (Date().addingTimeInterval(600), nil, newWindow)
                fastUntil = Date().addingTimeInterval(600)
            }
            return
        }
        let l = login(v)
        if !l.Host.isEmpty { open(v, l, .Direct, newWindow); return }
        if !ask && l.Route != .Ask { open(v, l, l.Route, newWindow); return }
        log("Checking how \(v.name) can be reached...")
        let port = l.Auth == .SSH ? 22 : 3389
        Task {
            async let pub = Net.reachable(v.pip, port), prv = Net.reachable(v.priv, port), b = Az.findBastion(for: v, want: l.Bastion, all: allBastions())
            let (p, q, bastion) = await (pub, prv, b)
            var ok = false, note = ""
            switch bastion { case .success(let x): ok = true; note = "Most secure - through Bastion '\(x.name)'."; case .failure(let e): note = e.text }
            choose(v, l, [
                RouteOption(route: .Bastion, name: "Azure Bastion", ok: ok, note: note),
                RouteOption(route: .Direct, name: "Public IP", ok: p, note: v.pip.isEmpty ? "This VM has no public IP." : p ? "Directly to \(v.pip)." : "\(v.pip) didn't answer on port \(port) (firewall or NSG)."),
                RouteOption(route: .Private, name: "Private IP", ok: q, note: v.priv.isEmpty ? "No private IP found." : q ? "Directly to \(v.priv) (you're on the VM's network or a VPN)." : "\(v.priv) isn't reachable from this network (needs a VPN).")
            ], newWindow)
        }
    }
    private func choose(_ v: VM, _ l: Login, _ o: [RouteOption], _ newWindow: Bool) {
        let ok = o.filter(\.ok)
        if ok.isEmpty {
            log("\(v.name): no way to connect was found.")
            alert("VM Deck couldn't find a way to reach \(v.name)", o.map { "\($0.name): \($0.note)" }.joined(separator: "\n\n"))
        } else if ok.count == 1 {
            log("\(v.name): connecting through \(ok[0].name) (the only way available)."); open(v, l, ok[0].route, newWindow)
        } else {
            present(.routes(v, o) { r, remember in
                if remember { var n = self.login(v); n.Route = r; self.saveLogin(v, n) }
                self.open(v, l, r, newWindow)
            })
        }
    }
    func allBastions() async -> [Bastion] {
        if let c = bastionCache, Date().timeIntervalSince(c.at) < 900 { return c.all }
        let a = await Az.bastions(); bastionCache = (Date(), a); return a
    }

    private func open(_ v: VM, _ l: Login, _ route: Route, _ newWindow: Bool) {
        if route == .Bastion {
            Task {
                switch await Az.findBastion(for: v, want: l.Bastion, all: allBastions()) {
                case .failure(let e): log("\(v.name): \(e.text)"); alert("Can't use Azure Bastion", e.text)
                case .success(let b):
                    if l.Auth == .SSH { sshLogin(v, l) { self.bastionSsh(v, b, $0) } } else { startRdp(v, l, "127.0.0.1", 0, b, newWindow) }
                }
            }
            return
        }
        let addr = l.Host.isEmpty ? (route == .Private ? v.priv : v.pip) : l.Host
        if addr.isEmpty { log("\(v.name) has no \(route == .Private ? "private" : "public") address. Set 'Connect through' to Automatic under Connection Settings."); return }
        if l.Auth == .SSH { sshLogin(v, l) { self.ssh(v, $0, route, addr, 22) }; return }
        startRdp(v, l, addr, 3389, nil, newWindow)
    }
    private func connectOther(_ v: VM, _ newWindow: Bool) {
        guard let c = v.other else { return }
        switch c.type {
        case "VNC":
            var u = URLComponents(); u.scheme = "vnc"; u.host = c.address; u.port = c.port
            if !c.user.isEmpty { u.user = c.user }
            if let url = u.url { NSWorkspace.shared.open(url); log("Opened \(v.name) in Screen Sharing.") }
        case "SSH":
            var l = Login(Auth: .SSH, User: c.user); l.SshAuth = c.sshAuth; l.KeyFile = c.keyFile
            sshLogin(v, l) { self.ssh(v, $0, .Direct, c.address, c.port) }
        default: startRdp(v, Login(Auth: .Other, User: c.user), c.address, c.port, nil, newWindow)
        }
    }

    func askCreds(_ v: VM, _ l: Login, then: @escaping ((user: String, password: String)) -> Void) {
        if l.Auth != .Ask, let k = Keychain.get(v.id) { then(k); return }
        let hint: String
        switch l.Auth {
        case .Local: hint = "Enter an account that exists on the VM itself."
        case .Domain: hint = "Enter your domain account as DOMAIN\\username or user@domain."
        case .Other: hint = "Enter an account on that computer (for a Microsoft account, use its email address)."
        default: hint = "Enter the account to sign in with."
        }
        present(.creds(v, hint: hint, user: l.User, done: then))
    }
    func add(_ s: Session, _ newWindow: Bool) {
        let w = targetWorkspace()
        w.tiles.append(s); tab = .session(w.id)
        // Start after the tab has been laid out, so the session opens at the right size
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { if newWindow { s.popOut(fullScreen: false) }; s.start() }
    }
    func startRdp(_ v: VM, _ l: Login, _ addr: String, _ port: Int, _ b: Bastion?, _ newWindow: Bool) {
        func go(_ k: (user: String, password: String)?) {
            let s = Session(app: self, vm: v, login: l, addr: addr, port: port, creds: k, bastion: b)
            add(s, newWindow)
        }
        if l.Auth == .Entra { go(nil) } else { askCreds(v, l) { go($0) } }
    }

    // MARK: SSH (opens in Terminal)

    func sshLogin(_ v: VM, _ l: Login, then: @escaping (Login) -> Void) {
        let ready = (l.SshAuth == "Entra" && v.other == nil) || (!l.User.isEmpty && (l.SshAuth == "Password" || (l.SshAuth == "Key" && FileManager.default.fileExists(atPath: l.KeyFile))))
        if ready { then(l) } else { present(.ssh(v, l, done: then)) }
    }
    func rememberSsh(_ v: VM, _ l: Login) {
        if let c = v.other, let i = computers.firstIndex(where: { $0.id == c.id }) {
            computers[i].user = l.User; computers[i].sshAuth = l.SshAuth; computers[i].keyFile = l.KeyFile; Store.save("computers.json", computers)
        } else { var n = login(v); n.Auth = .SSH; n.User = l.User; n.SshAuth = l.SshAuth; n.KeyFile = l.KeyFile; saveLogin(v, n) }
    }
    func ssh(_ v: VM, _ l: Login, _ r: Route, _ addr: String, _ port: Int) {
        var a: [String]
        if l.SshAuth == "Entra" {
            a = [Az.path ?? "az", "ssh", "vm", "--resource-group", v.rg, "--name", v.name, "--subscription", v.sub] + (r == .Private ? ["--prefer-private-ip"] : [])
        } else { a = ["ssh"] + (l.SshAuth == "Key" ? ["-i", l.KeyFile] : []) + ["-p", "\(port)", "-l", l.User, "--", addr] }
        terminal("SSH - \(v.name)", a)
        log("SSH window opened for \(v.name).")
    }
    private func bastionSsh(_ v: VM, _ b: Bastion, _ l: Login) {
        var a = [Az.path ?? "az", "network", "bastion", "ssh", "--name", b.name, "--resource-group", b.rg, "--subscription", b.sub, "--target-resource-id", v.resourceId]
        switch l.SshAuth {
        case "Key": a += ["--auth-type", "ssh-key", "--username", l.User, "--ssh-key", l.KeyFile]
        case "Entra": a += ["--auth-type", "AAD"]
        default: a += ["--auth-type", "password", "--username", l.User]
        }
        terminal("SSH - \(v.name) (Bastion)", a)
        log("SSH window opened for \(v.name) through Azure Bastion \(b.name).")
    }
    static func terminalScript(_ title: String, _ args: [String]) -> String {
        """
        #!/bin/zsh
        rm -f -- "$0"
        export PATH=\(shellQuote(Az.env["PATH"] ?? "/usr/bin:/bin"))
        export AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt
        clear
        print -r -- \(shellQuote(title))
        exec \(args.map(shellQuote).joined(separator: " "))

        """
    }
    private func terminal(_ title: String, _ args: [String]) {
        let f = Store.dir.appendingPathComponent("ssh-\(UUID().uuidString).command")
        do {
            try Self.terminalScript(title, args).write(to: f, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.path)
            NSWorkspace.shared.open([f], withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"), configuration: NSWorkspace.OpenConfiguration())
        } catch { log("Could not open Terminal: \(error.localizedDescription)") }
    }

    // MARK: Tabs and tiles (up to 8 sessions per tab)

    func workspace(_ id: UUID) -> Workspace? { workspaces.first { $0.id == id } }
    private func newWorkspace() -> Workspace { let w = Workspace(); workspaces.append(w); return w }
    private func targetWorkspace() -> Workspace {
        if sideBySide, let id = lastWorkspace, let w = workspace(id), w.tiles.count < 8 { return w }
        return newWorkspace()
    }
    func home(_ s: Session) -> Workspace? { workspaces.first { $0.tiles.contains { $0 === s } } }
    func remove(_ s: Session) {
        guard let w = home(s) else { return }
        w.tiles.removeAll { $0 === s }; if w.focused == s.id { w.focused = nil }
        log("Session to \(s.vm.name) closed."); prune(w)
    }
    private func prune(_ w: Workspace) {
        objectWillChange.send()
        guard w.tiles.isEmpty else { return }
        workspaces.removeAll { $0 === w }
        if tab == .session(w.id) { tab = .vms }
    }
    @discardableResult func move(_ s: Session, to t: Workspace) -> Bool {
        guard let w = home(s), w !== t else { return true }
        if t.tiles.count >= 8 { log("That tab already has 8 sessions - \(s.vm.name) stays where it is."); return false }
        w.tiles.removeAll { $0 === s }; if w.focused == s.id { w.focused = nil }
        t.tiles.append(s); prune(w)
        return true
    }
    func merge(_ a: Workspace, into b: Workspace) { for s in a.tiles where !move(s, to: b) { break }; tab = .session(b.id) }
    func mergeAll(into b: Workspace) { for w in workspaces where w !== b { merge(w, into: b) } }
    func split(_ w: Workspace) { for s in w.tiles.dropFirst() { move(s, to: newWorkspace()) } }
    func ownTab(_ s: Session) { let w = newWorkspace(); move(s, to: w); tab = .session(w.id) }
    func show(_ s: Session) {
        if let w = s.window { w.makeKeyAndOrderFront(nil); return }
        guard let w = home(s) else { return }
        if w.tiles.count > 1 { w.focused = s.id }
        tab = .session(w.id)
    }
    private func updateThumbs() {
        guard tab == .overview else { return }
        for s in sessions where s.state == .connected { s.thumb = s.view.snapshot() }
    }
    func typeClipboard(_ s: Session) {
        guard let t = NSPasteboard.general.string(forType: .string), !t.isEmpty else { log("The clipboard has no text to type."); return }
        if t.count > 2000 && !confirm("Type \(t.count) characters into \(s.vm.name)?", "The clipboard holds a lot of text.", "Type") { return }
        s.view.window?.makeFirstResponder(s.view); s.view.typeText(t)
        log("Typing \(t.count) characters into \(s.vm.name).")
    }

    // MARK: Other computers

    func saveComputer(_ c: Computer) {
        if let i = computers.firstIndex(where: { $0.id == c.id }) { computers[i] = c } else { computers.append(c) }
        Store.save("computers.json", computers); log("\(c.name) saved.")
    }
    func removeComputers() {
        let s = selected.filter { $0.other != nil }
        if s.isEmpty { log("Select a computer under Other computers first."); return }
        if !confirm("Remove \(s.map(\.name).joined(separator: ", "))?", "This removes it from the list, along with its saved password.", "Remove") { return }
        for v in s { computers.removeAll { $0.id == v.other?.id }; Keychain.remove(v.id); trusted[v.id] = nil }
        Store.save("computers.json", computers); Store.save("trusted-certificates.json", trusted)
    }
}
