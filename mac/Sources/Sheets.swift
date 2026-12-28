import SwiftUI

struct SheetView: View {
    let sheet: Sheet
    var body: some View {
        switch sheet {
        case .accounts: AccountsSheet()
        case .about: AboutSheet()
        case .newLocal: NewLocalSheet()
        case .settings(let v): SettingsSheet(vm: v)
        case .computer(let c): ComputerSheet(existing: c)
        case .creds(let v, let h, let u, let d): CredsSheet(vm: v, hint: h, user: u, done: d)
        case .ssh(let v, let l, let d): SshSheet(vm: v, login: l, done: d)
        case .routes(let v, let o, let d): RoutesSheet(vm: v, options: o, done: d)
        }
    }
}

struct Frame<C: View>: View {
    let title: String, ok: String
    var width: CGFloat = 480, okDisabled = false, showCancel = true
    let action: () -> Void
    @ViewBuilder var content: C
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title3).bold()
            content
            HStack {
                Spacer()
                if showCancel { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
                Button(ok) { dismiss(); action() }.keyboardShortcut(.defaultAction).disabled(okDisabled)
            }
        }.padding(20).frame(width: width)
    }
}
func note(_ s: String) -> some View { Text(s).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }

struct KeyPicker: View {
    @Binding var path: String
    var body: some View {
        HStack {
            TextField("SSH key file", text: $path)
            Button("Browse...") {
                let p = NSOpenPanel(); p.message = "Choose your SSH private key"; p.showsHiddenFiles = true
                p.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/.ssh")
                if p.runModal() == .OK { path = p.url?.path ?? path }
            }
        }
    }
}

struct AccountsSheet: View {
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var tenant = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Azure accounts").font(.title3).bold()
            if app.accounts.isEmpty { note("No account with subscriptions is signed in yet.") }
            ForEach(app.accounts, id: \.user) { a in
                HStack { Image(systemName: "person.crop.circle.fill"); Text(a.user); Text("\(a.count) subscription(s)").foregroundStyle(.secondary); Spacer(); Button("Sign Out") { app.signOut(a.user) } }
            }
            Divider()
            TextField("Directory (optional)", text: $tenant, prompt: Text("Directory, e.g. contoso.com (optional)"))
            note("Use a directory when you're a guest in another organization, or when it asks for its own multi-factor sign-in. Several accounts can be signed in at once.")
            if let t = app.loginText {
                HStack(alignment: .top) { ProgressView().controlSize(.small); Text(t).textSelection(.enabled).fixedSize(horizontal: false, vertical: true); Spacer(); Button("Cancel Sign-in") { app.cancelSignIn() } }
                    .padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Button("Sign In With a Code") { app.signIn(tenant: tenant.trimmingCharacters(in: .whitespaces), code: true) }.disabled(app.loginText != nil)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Sign In") { app.signIn(tenant: tenant.trimmingCharacters(in: .whitespaces), code: false) }.keyboardShortcut(.defaultAction).disabled(app.loginText != nil)
            }
        }.padding(20).frame(width: 520)
    }
}

struct SettingsSheet: View {
    @EnvironmentObject var app: AppModel
    let vm: VM
    @State private var l = Login()
    @State private var bastions: [Bastion]?
    @State private var searching = false
    var body: some View {
        Frame(title: "Connection settings - \(vm.name)", ok: "Save", width: 540) { app.saveLogin(vm, l); app.log("Connection settings for \(vm.name) saved.") } content: {
            Form {
                Picker("Sign in with", selection: $l.Auth) {
                    Text("Local account on the VM").tag(Auth.Local); Text("Microsoft Entra ID").tag(Auth.Entra); Text("Domain account").tag(Auth.Domain)
                    Text("Ask every time").tag(Auth.Ask); Text("SSH (Linux VMs)").tag(Auth.SSH)
                }
                if l.Auth != .Ask { TextField(l.Auth == .Entra ? "Entra username (optional)" : "Username", text: $l.User) }
                if l.Auth == .SSH {
                    Picker("SSH sign-in", selection: $l.SshAuth) { Text("Ask me").tag(""); Text("Password").tag("Password"); Text("SSH key file").tag("Key"); Text("Entra ID").tag("Entra") }
                    if l.SshAuth == "Key" { KeyPicker(path: $l.KeyFile) }
                }
                TextField("Custom address", text: $l.Host, prompt: Text("Leave empty to use the VM's own IP"))
                Picker("Connect through", selection: $l.Route) { Text("Automatic (check each time)").tag(Route.Ask); Text("Azure Bastion").tag(Route.Bastion); Text("Public IP").tag(Route.Direct); Text("Private IP (VPN)").tag(Route.Private) }
                if l.Route == .Ask || l.Route == .Bastion {
                    HStack {
                        Picker("Bastion", selection: $l.Bastion) {
                            Text("Find automatically").tag("")
                            if !l.Bastion.isEmpty && !(bastions ?? []).contains(where: { $0.id == l.Bastion }) { Text(l.Bastion.split(separator: "/").last.map(String.init) ?? "").tag(l.Bastion) }
                            ForEach(bastions ?? []) { b in Text("\(b.name) [\(b.rg)]" + (b.usable ? "" : " (needs Standard SKU + native client)")).tag(b.id) }
                        }
                        Button(searching ? "Searching..." : "Find") { searching = true; Task { bastions = await app.allBastions(); searching = false } }.disabled(searching)
                    }
                    if bastions?.isEmpty == true { note("No Azure Bastion hosts were found in the subscriptions you can access.") }
                }
            }
            if l.Auth == .Entra { note("The VM must be Entra-joined, and you need the Virtual Machine Administrator Login or User Login role. You sign in on Microsoft's page when connecting.") }
        }.onAppear { l = app.login(vm) }
    }
}

struct ComputerSheet: View {
    @EnvironmentObject var app: AppModel
    let existing: Computer?
    @State private var c = Computer()
    @State private var port = "3389"
    static let ports = ["RDP": 3389, "SSH": 22, "VNC": 5900]
    var valid: Bool { !c.name.trimmingCharacters(in: .whitespaces).isEmpty && !c.address.trimmingCharacters(in: .whitespaces).isEmpty && (1...65535).contains(Int(port) ?? 0) }
    var body: some View {
        Frame(title: existing == nil ? "Add a computer" : "Edit \(existing!.name)", ok: "Save", okDisabled: !valid) {
            c.port = Int(port) ?? 3389; c.name = c.name.trimmingCharacters(in: .whitespaces); c.address = c.address.trimmingCharacters(in: .whitespaces); app.saveComputer(c)
        } content: {
            Form {
                TextField("Name", text: $c.name)
                Picker("Type", selection: $c.type) { Text("Remote Desktop (Windows)").tag("RDP"); Text("SSH (Linux, Mac, network devices)").tag("SSH"); Text("VNC (Mac Screen Sharing)").tag("VNC") }
                    .onChange(of: c.type) { old, new in if Int(port) == Self.ports[old] { port = "\(Self.ports[new]!)" } }
                TextField("Address", text: $c.address); TextField("Port", text: $port)
                TextField("Username (optional)", text: $c.user)
                if c.type == "SSH" {
                    Picker("SSH sign-in", selection: $c.sshAuth) { Text("Ask me").tag(""); Text("Password").tag("Password"); Text("SSH key file").tag("Key") }
                    if c.sshAuth == "Key" { KeyPicker(path: $c.keyFile) }
                }
            }
            note(c.type == "RDP" ? "Windows Pro, Enterprise or Server with Remote Desktop turned on. Opens in a tab, like Azure VMs." : c.type == "SSH" ? "Opens in Terminal." : "Opens in the Mac's built-in Screen Sharing.")
        }.onAppear { if let e = existing { c = e; port = "\(e.port)" } }
    }
}

struct CredsSheet: View {
    @EnvironmentObject var app: AppModel
    let vm: VM, hint: String
    @State var user: String
    let done: ((user: String, password: String)) -> Void
    @State private var password = ""
    @State private var remember = false
    @FocusState private var focus: Int?
    var body: some View {
        Frame(title: "Sign in to \(vm.name)", ok: "Connect", width: 420, okDisabled: user.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty) {
            let u = user.trimmingCharacters(in: .whitespaces)
            if remember && !Keychain.set(vm.id, user: u, password: password) { app.log("The password could not be saved in your keychain.") }
            done((u, password))
        } content: {
            note(hint)
            Form { TextField("Username", text: $user).focused($focus, equals: 0); SecureField("Password", text: $password).focused($focus, equals: 1); Toggle("Remember in my keychain", isOn: $remember) }
        }.onAppear { focus = user.isEmpty ? 0 : 1 }
    }
}

struct SshSheet: View {
    @EnvironmentObject var app: AppModel
    let vm: VM
    @State var login: Login
    let done: (Login) -> Void
    @State private var remember = true
    var ok: Bool { login.SshAuth == "Entra" || (!login.User.isEmpty && (login.SshAuth != "Key" || FileManager.default.fileExists(atPath: login.KeyFile))) }
    var body: some View {
        Frame(title: "SSH sign-in - \(vm.name)", ok: "Connect", okDisabled: !ok) { if remember { app.rememberSsh(vm, login) }; done(login) } content: {
            Form {
                Picker("Method", selection: $login.SshAuth) {
                    Text("Password (typed in Terminal)").tag("Password"); Text("SSH key file").tag("Key")
                    if vm.other == nil { Text("Microsoft Entra ID").tag("Entra") }
                }
                if login.SshAuth != "Entra" { TextField("Username", text: $login.User) }
                if login.SshAuth == "Key" { KeyPicker(path: $login.KeyFile) }
                Toggle("Remember for this machine", isOn: $remember)
            }
        }.onAppear { if login.SshAuth.isEmpty { login.SshAuth = "Password" } }
    }
}

struct RoutesSheet: View {
    let vm: VM, options: [RouteOption], done: (Route, Bool) -> Void
    @State private var pick: Route = .Ask
    @State private var remember = false
    var body: some View {
        Frame(title: "Connect to \(vm.name)", ok: "Connect", width: 520, okDisabled: !options.contains { $0.route == pick && $0.ok }) { done(pick, remember) } content: {
            note("There's more than one way to reach \(vm.name). How do you want to connect?")
            Picker("", selection: $pick) {
                ForEach(options) { o in
                    VStack(alignment: .leading) { Text(o.name).bold(); Text(o.note).font(.callout).foregroundStyle(.secondary) }.tag(o.route).disabled(!o.ok).padding(.vertical, 4)
                }
            }.pickerStyle(.radioGroup).labelsHidden()
            Toggle("Remember my choice for this VM", isOn: $remember)
        }.onAppear { pick = options.first(where: \.ok)?.route ?? .Direct }
    }
}

struct AboutSheet: View {
    var body: some View {
        Frame(title: "VM Deck \(AppModel.version)", ok: "Close", width: 420, showCancel: false) {} content: {
            Text("List, start, stop and connect to Azure VMs.")
            Link("github.com/\(AppModel.repo)", destination: URL(string: "https://github.com/\(AppModel.repo)")!)
            note("Remote Desktop by FreeRDP. Local VMs by QEMU, which is a separate program under the GNU GPL, with swtpm and Windows drivers from the virtio-win project. License texts are inside the app, under Contents/Resources/Licenses.")
        }
    }
}
