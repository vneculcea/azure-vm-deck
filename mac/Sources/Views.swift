import SwiftUI

struct ContentView: View {
    @EnvironmentObject var app: AppModel
    var body: some View {
        VStack(spacing: 0) {
            TabStrip()
            Divider()
            Group {
                switch app.tab {
                case .vms: VMList()
                case .overview: Overview()
                case .activity: ActivityLog()
                case .session(let id): if let w = app.workspace(id) { WorkspaceView(ws: w).id(id) }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if app.loading { ProgressView().controlSize(.mini) }
                Text(app.status).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text("\(app.rows.count) of \(app.total) shown").foregroundStyle(.secondary)
            }.font(.callout).padding(.horizontal, 10).padding(.vertical, 5)
        }
        .toolbar { tools }
        .searchable(text: $app.search, placement: .toolbar, prompt: "Search VMs")
        .sheet(item: $app.sheet, onDismiss: app.sheetClosed) { SheetView(sheet: $0).environmentObject(app) }
    }
    @ToolbarContentBuilder var tools: some ToolbarContent {
        ToolbarItemGroup {
            tool("Refresh", "arrow.clockwise") { app.refresh() }.disabled(app.loading)
            tool("Accounts", "person.crop.circle") { app.present(.accounts) }
            tool("Connect", text: true, "display") { app.connectSelected() }
            tool("Start", text: true, "play.fill") { app.power("start", "Start") }
            tool("Stop", text: true, "stop.fill") { app.power("deallocate", "Stop") }.help("Stop and deallocate, which ends compute billing")
            tool("Restart", text: true, "arrow.triangle.2.circlepath") { app.power("restart", "Restart") }
            tool("Settings", "slider.horizontal.3") { editSelected(app) }.help("Connection settings for the selected VM")
            Menu {
                Button("New VM on This Mac...") { app.newLocalVM() }
                Button("Add a Computer...") { app.present(.computer(nil)) }
            } label: { Label("Add", systemImage: "plus") }.help("Create a VM on this Mac, or add a computer")
            Toggle(isOn: $app.sideBySide) { Label("Side by Side", systemImage: "rectangle.split.2x1") }.help("Add new connections to the session tab you used last, up to 8 per tab")
        }
    }
    @ViewBuilder func tool(_ t: String, text: Bool = false, _ i: String, _ a: @escaping () -> Void) -> some View {
        if text { Button(action: a) { Label(t, systemImage: i).labelStyle(.titleAndIcon) }.help(t) } else { Button(action: a) { Label(t, systemImage: i) }.help(t) }
    }
}

@MainActor func editSelected(_ app: AppModel) {
    let s = app.selected
    guard s.count == 1 else { app.log("Select exactly one VM to change its connection settings."); return }
    if s[0].local != nil { app.log("VMs on this Mac have no connection settings: they open in a tab by themselves."); return }
    app.present(s[0].other != nil ? .computer(s[0].other) : .settings(s[0]))
}

// MARK: - Tabs

struct TabStrip: View {
    @EnvironmentObject var app: AppModel
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                TabButton(title: "VMs", icon: "server.rack", tab: .vms)
                TabButton(title: app.sessions.isEmpty ? "Overview" : "Overview (\(app.sessions.count))", icon: "square.grid.2x2", tab: .overview)
                TabButton(title: "Activity", icon: "list.bullet.rectangle", tab: .activity)
                if !app.workspaces.isEmpty { Divider().frame(height: 18) }
                ForEach(app.workspaces) { w in
                    TabButton(title: w.title, icon: w.tiles.count > 1 ? "rectangle.split.2x2" : "display", tab: .session(w.id)).contextMenu { menu(w) }
                }
            }.padding(.horizontal, 8).padding(.vertical, 5)
        }.background(.bar)
    }
    @ViewBuilder func menu(_ w: Workspace) -> some View {
        let others = app.workspaces.filter { $0 !== w }
        Menu("Merge This Tab Into") { ForEach(others) { o in Button(o.title + (o.tiles.count >= 8 ? " (full)" : "")) { app.merge(w, into: o) }.disabled(o.tiles.count >= 8) } }.disabled(others.isEmpty)
        Button("Merge All Session Tabs Into This One") { app.mergeAll(into: w) }.disabled(others.isEmpty)
        Button("Split Into Separate Tabs") { app.split(w) }.disabled(w.tiles.count < 2)
        Divider()
        Button("Disconnect All in This Tab") { w.tiles.forEach { $0.close() } }
    }
}
struct TabButton: View {
    @EnvironmentObject var app: AppModel
    let title: String, icon: String, tab: Tab
    var body: some View {
        let on = app.tab == tab
        Button { app.tab = tab } label: {
            Label(title, systemImage: icon).lineLimit(1).padding(.horizontal, 10).padding(.vertical, 5)
                .background(on ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 6)).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
    }
}

// MARK: - VM list

struct VMList: View {
    @EnvironmentObject var app: AppModel
    var body: some View {
        Table(app.rows, selection: $app.selection) {
            TableColumn("") { (v: VM) in
                let f = app.favs.contains(v.id)
                Button { app.toggleFav(v.id) } label: { Image(systemName: f ? "star.fill" : "star").foregroundStyle(f ? Color.yellow : Color.secondary) }
                    .buttonStyle(.plain).accessibilityLabel(f ? "Remove \(v.name) from favorites" : "Add \(v.name) to favorites")
            }.width(22)
            TableColumn("Name") { (v: VM) in Text(v.name).fontWeight(.medium) }.width(min: 110, ideal: 170)
            TableColumn("State") { (v: VM) in state(v) }.width(min: 90, ideal: 130)
            TableColumn("Sign-in") { (v: VM) in Text(v.local != nil ? "Local" : v.other == nil ? app.login(v).Auth.rawValue : v.os) }.width(min: 50, ideal: 70)
            TableColumn("Via") { (v: VM) in Text(v.other == nil && v.local == nil ? app.login(v).routeLabel : "Direct") }.width(min: 50, ideal: 75)
            TableColumn("IP address") { (v: VM) in Text(v.ip).monospacedDigit() }.width(min: 90, ideal: 120)
            TableColumn("OS / size") { (v: VM) in Text(v.other == nil ? "\(v.os)  \(v.size.replacingOccurrences(of: "Standard_", with: ""))" : v.os) }.width(min: 80, ideal: 140)
            TableColumn("Resource group") { (v: VM) in Text(v.rg) }.width(min: 80, ideal: 130)
            TableColumn("Subscription") { (v: VM) in Text(v.loc.isEmpty ? v.subName : "\(v.subName) (\(v.loc))") }.width(min: 80, ideal: 170)
            TableColumn("Account") { (v: VM) in Text(v.user) }.width(min: 80, ideal: 180)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if !ids.isEmpty {
                item("Connect", ids) { app.connectSelected() }
                item("Connect in a New Window", ids) { app.connectSelected(newWindow: true) }
                item("Connect - Choose How", ids) { app.connectSelected(ask: true) }
                Divider()
                item("Start", ids) { app.power("start", "Start") }
                item("Stop (Deallocate)", ids) { app.power("deallocate", "Stop") }
                item("Restart", ids) { app.power("restart", "Restart") }
                if ids.contains(where: { $0.hasPrefix("local:") }) {
                    item("Open the VM's Own Screen", ids) { app.selected.filter { $0.local != nil && $0.running }.forEach { app.openConsole($0) } }
                    item("Force Off", ids) { app.forceOff(app.selected) }
                    item("Delete VM...", ids) { app.deleteLocal(app.selected) }
                }
                Divider()
                item("Connection Settings...", ids) { editSelected(app) }
                item("Add or Remove Favorite", ids) { ids.forEach(app.toggleFav) }
                item("Forget Saved Password", ids) { ids.forEach(Keychain.remove); app.log("Saved password removed.") }
                if ids.contains(where: { $0.hasPrefix("other:") }) { item("Remove Computer", ids) { app.removeComputers() } }
            }
        } primaryAction: { ids in app.selection = ids; app.connectSelected() }
        .overlay {
            if app.rows.isEmpty && !app.loading {
                ContentUnavailableView(app.total == 0 ? "No VMs yet" : "No matches", systemImage: "server.rack",
                    description: Text(app.total == 0 ? "Sign in with Accounts, or use Add Computer for a machine outside Azure." : "Change the search or turn off Favorites Only."))
            }
        }
    }
    func item(_ t: String, _ ids: Set<String>, _ a: @escaping () -> Void) -> some View { Button(t) { app.selection = ids; a() } }
    func state(_ v: VM) -> some View {
        let s = app.pendingState[v.id] ?? v.state
        let c: Color = v.other != nil ? .blue : s == "running" ? .green : (s == "deallocated" || s == "stopped") ? .secondary : .orange
        return HStack(spacing: 5) { Circle().fill(c).frame(width: 8, height: 8); Text(s) }
    }
}

struct ActivityLog: View {
    @EnvironmentObject var app: AppModel
    var body: some View {
        ScrollView { Text(app.activity.joined(separator: "\n")).font(.system(.callout, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10) }
            .defaultScrollAnchor(.bottom)
    }
}

// MARK: - Sessions

struct WorkspaceView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var ws: Workspace
    var body: some View {
        let shown = ws.tiles.filter { ws.focused == nil || ws.focused == $0.id }, n = shown.count
        let cols = n <= 3 ? max(1, n) : n == 4 ? 2 : n <= 6 ? 3 : 4
        let rows = stride(from: 0, to: n, by: cols).map { Array(shown[$0..<min(n, $0 + cols)]) }
        VStack(spacing: 4) {
            ForEach(rows, id: \.first!.id) { r in
                HStack(spacing: 4) {
                    ForEach(r) { TileView(s: $0, ws: ws) }
                    ForEach(0..<(cols - r.count), id: \.self) { _ in Color.clear }
                }
            }
        }.background(Color(white: 0.17))
    }
}

struct TileView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var s: Session
    @ObservedObject var ws: Workspace
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(s.state == .connected ? .green : s.failed ? .red : .orange).frame(width: 8, height: 8)
                Text(s.title).bold().lineLimit(1)
                Text(s.status).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(s.status)
                Spacer(minLength: 4)
                if ws.tiles.count > 1 { Button(ws.focused == s.id ? "Show All" : "Focus") { ws.focused = ws.focused == s.id ? nil : s.id } }
                Button { s.popOut(fullScreen: true) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }.help("Full screen (Control+Option+Return)").accessibilityLabel("Full screen").disabled(s.state != .connected)
                Menu("More") {
                    Button("Type Clipboard Into This VM") { app.typeClipboard(s) }.disabled(s.state != .connected)
                    Button("Send Ctrl+Alt+Del") { s.view.sendCtrlAltDel() }.disabled(s.state != .connected)
                    Divider()
                    Button("Open in Its Own Window") { s.popOut(fullScreen: false) }
                    Button("Move to Its Own Tab") { app.ownTab(s) }.disabled(ws.tiles.count < 2)
                    Button(s.isConsole ? "Switch to Remote Desktop" : "Try Another Way to Connect") { retry() }.disabled(s.isConsole && s.vm.os != "Windows")
                }.fixedSize()
                Button("Disconnect") { s.close() }
            }.controlSize(.small).padding(.horizontal, 8).padding(.vertical, 5).background(.bar)
            ZStack {
                Color.black
                if s.window == nil { RDPHost(s: s) }
                else { VStack { Text("\(s.vm.name) is open in its own window.").foregroundStyle(.white); Button("Bring It Back Here") { s.closeWindow() } } }
                if s.failed {
                    VStack(spacing: 10) {
                        Text(s.status).multilineTextAlignment(.center).textSelection(.enabled)
                        HStack { Button(s.isConsole ? "Start" : "Reconnect") { s.reconnect() }.keyboardShortcut(.defaultAction); if !s.isConsole { Button("Try Another Way") { retry() } } }
                    }.padding(20).frame(maxWidth: 460).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10)).padding()
                } else if s.state != .connected { ProgressView().controlSize(.large).colorScheme(.dark) }
            }
        }
    }
    func retry() { let v = s.vm; s.close(); app.connect(v, ask: true) }
}

/// Hosts a session's live view. The view belongs to the session, so it survives moving between tabs.
struct RDPHost: NSViewRepresentable {
    let s: Session
    final class Box: NSView { override func layout() { super.layout(); subviews.first?.frame = bounds } }
    func makeNSView(context: Context) -> Box { Box() }
    func updateNSView(_ b: Box, context: Context) {
        let view = s.view
        // While the session has its own window, a late redraw of the tab must not take the view back
        guard s.window == nil, view.superview !== b else { return }
        view.removeFromSuperview(); view.frame = b.bounds; view.autoresizingMask = [.width, .height]; b.addSubview(view)
        DispatchQueue.main.async { [weak view] in if let v = view { v.window?.makeFirstResponder(v) } }
    }
}

struct Overview: View {
    @EnvironmentObject var app: AppModel
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300, maximum: 420), spacing: 14)], spacing: 14) { ForEach(app.sessions) { Card(s: $0) } }.padding(14)
        }
        .overlay { if app.sessions.isEmpty { ContentUnavailableView("No open sessions", systemImage: "square.grid.2x2", description: Text("Connect to a VM and its live preview appears here.")) } }
        .onAppear { app.sessions.forEach { if $0.state == .connected { $0.thumb = $0.view.snapshot() } } }
    }
    struct Card: View {
        @EnvironmentObject var app: AppModel
        @ObservedObject var s: Session
        var body: some View {
            Button { app.show(s) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    ZStack { Color.black; if let t = s.thumb { Image(nsImage: t).resizable().scaledToFit() } }.aspectRatio(16 / 10, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 6))
                    Text(s.title).bold()
                    Text(s.status).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }.padding(8).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            }.buttonStyle(.plain)
        }
    }
}
