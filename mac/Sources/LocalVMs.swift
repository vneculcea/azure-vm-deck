import AppKit
import Network
import SwiftUI

/// A virtual machine on this Mac. VM Deck runs it with its own copy of QEMU.
struct LocalVM: Codable, Equatable, Identifiable {
    var id = String(UUID().uuidString.prefix(8)).lowercased()
    var name = "", windows = true, iso = ""
    var cpu = 4, memoryGB = 8, diskGB = 64
    var port = 0                    // on this Mac only; leads to the VM's Remote Desktop
    var dir: URL { Engine.vms.appendingPathComponent(id) }
    var screen: String { dir.appendingPathComponent("vnc.sock").path }
    /// Nothing installed yet: the disk file is still nearly empty.
    var blank: Bool { ((try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("disk.qcow2").path))?[.size] as? Int ?? 0) < 50_000_000 }
}

extension VM {
    init(_ l: LocalVM, running on: Bool) {
        id = "local:\(l.id)"; name = l.name; local = l; subName = "This Mac"; user = "VM Deck"
        os = l.windows ? "Windows" : "Linux"; power = on ? "VM running" : "VM stopped"
        size = "\(l.cpu) cores, \(l.memoryGB) GB"
    }
}

enum Engine {
    static let vms: URL = {
        let u = Store.dir.appendingPathComponent("vms")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return u
    }()
    static let root = Bundle.main.resourceURL!.appendingPathComponent("engine")
    static func tool(_ n: String) -> URL { root.appendingPathComponent("bin/\(n)") }
    static func share(_ n: String) -> String { root.appendingPathComponent("share/\(n)").path }
    static var available: Bool { FileManager.default.isExecutableFile(atPath: tool("qemu-system-aarch64").path) }

    static func create(_ l: LocalVM) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: l.dir.appendingPathComponent("tpm"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try fm.copyItem(atPath: share(l.windows ? "efi-vars-windows.fd" : "efi-vars.fd"), toPath: l.dir.appendingPathComponent("vars.fd").path)
            let r = await run(tool("qemu-img"), ["create", "-q", "-f", "qcow2", "disk.qcow2", "\(l.diskGB)G"], in: l.dir)
            if !r.ok { throw Failure(r.err) }
        } catch { try? fm.removeItem(at: l.dir); throw error }
    }

    static func arguments(_ l: LocalVM) -> [String] {
        func q(_ p: String) -> String { p.replacingOccurrences(of: ",", with: ",,") }   // commas separate QEMU's options
        let cd = !l.iso.isEmpty && FileManager.default.fileExists(atPath: l.iso), first = l.blank
        var a = ["-L", root.appendingPathComponent("share").path, "-name", q(l.name), "-machine", "virt", "-accel", "hvf", "-cpu", "host",
                 "-smp", "\(l.cpu)", "-m", "\(l.memoryGB * 1024)", "-nodefaults", "-pidfile", "qemu.pid",
                 "-drive", "if=pflash,format=raw,readonly=on,file=" + q(share("efi-code.fd")), "-drive", "if=pflash,format=raw,file=vars.fd",
                 "-device", "qemu-xhci", "-device", "usb-kbd", "-device", "usb-tablet",
                 "-audiodev", "coreaudio,id=snd,in.voices=0", "-device", "intel-hda", "-device", "hda-output,audiodev=snd",
                 "-drive", "if=none,id=hd,format=qcow2,discard=unmap,file=disk.qcow2",
                 "-device", (l.windows ? "nvme,drive=hd,serial=vmdeck" : "virtio-blk-pci,drive=hd") + ",bootindex=\(first ? 2 : 1)",
                 "-netdev", "user,id=net" + (l.windows ? ",hostfwd=tcp:127.0.0.1:\(l.port)-:3389" : ""), "-device", "virtio-net-pci,netdev=net,romfile=",
                 "-device", "virtio-rng-pci", "-vnc", "unix:vnc.sock", "-qmp", "unix:qmp.sock,server=on,wait=off"]
        if l.windows {
            // ppi=off: that part of the TPM device doesn't fit Apple silicon's memory pages
            a += ["-chardev", "socket,id=tpm,path=tpm.sock", "-tpmdev", "emulator,id=tpm0,chardev=tpm", "-device", "tpm-tis-device,tpmdev=tpm0,ppi=off",
                  "-device", "ramfb", "-rtc", "base=localtime",
                  "-drive", "if=none,id=drv,media=cdrom,readonly=on,file=" + q(share("windows-drivers.iso")), "-device", "usb-storage,drive=drv"]
        } else { a += ["-device", "virtio-gpu-pci,xres=1280,yres=800"] }
        if cd { a += ["-drive", "if=none,id=cd,media=cdrom,readonly=on,file=" + q(l.iso), "-device", "usb-storage,drive=cd,bootindex=\(first ? 1 : 2)"] }
        return a
    }

    /// Starts the VM. It keeps running if VM Deck quits, and is picked up again the next time VM Deck opens.
    static func start(_ l: LocalVM) async throws {
        for f in ["vnc.sock", "qmp.sock", "tpm.sock", "qemu.pid"] { try? FileManager.default.removeItem(at: l.dir.appendingPathComponent(f)) }
        if l.windows {
            let r = await run(tool("swtpm"), ["socket", "--tpm2", "--tpmstate", "dir=tpm", "--ctrl", "type=unixio,path=tpm.sock,mode=0600", "--flags", "startup-clear", "--terminate", "--daemon"], in: l.dir)
            if !r.ok { throw Failure("The VM's security chip could not start. \(r.err)") }
        }
        let logFile = l.dir.appendingPathComponent("engine.log")
        FileManager.default.createFile(atPath: logFile.path, contents: nil)
        let h = try FileHandle(forWritingTo: logFile), p = Process()
        p.executableURL = tool("qemu-system-aarch64"); p.arguments = arguments(l); p.currentDirectoryURL = l.dir
        p.standardInput = FileHandle.nullDevice; p.standardOutput = h; p.standardError = h
        try p.run()
        for _ in 0..<100 {
            if !p.isRunning { break }
            if await isRunning(l) { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if p.isRunning { p.terminate() }
        let why = ((try? String(contentsOf: logFile, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        throw Failure("The VM could not start. " + why.suffix(400))
    }
    static func isRunning(_ l: LocalVM) async -> Bool { await background { let f = open(l); if f >= 0 { close(f) }; return f >= 0 } }

    private static func background<T>(_ w: @escaping () -> T) async -> T { await withCheckedContinuation { k in DispatchQueue.global(qos: .userInitiated).async { k.resume(returning: w()) } } }
    private static func run(_ tool: URL, _ args: [String], in dir: URL) async -> AzResult {
        await background {
            let p = Process(), e = Pipe()
            p.executableURL = tool; p.arguments = args; p.currentDirectoryURL = dir
            p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = e
            do { try p.run() } catch { return AzResult(code: 126, out: "", err: error.localizedDescription) }
            p.waitUntilExit()
            // The TPM keeps running and holds the pipe open, so only read what's there
            return AzResult(code: p.terminationStatus, out: "", err: p.terminationStatus == 0 ? "" : String(decoding: e.fileHandleForReading.availableData, as: UTF8.self))
        }
    }

    // Control channel (QMP)
    private static func open(_ l: LocalVM) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0), path = l.dir.appendingPathComponent("qmp.sock").path
        var a = sockaddr_un(), on: Int32 = 1, t = timeval(tv_sec: 4, tv_usec: 0); a.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: a.sun_path) else { close(fd); return -1 }
        withUnsafeMutableBytes(of: &a.sun_path) { b in for (i, c) in path.utf8.enumerated() { b[i] = c } }
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4); setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
        let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        if r != 0 { close(fd); return -1 }
        return fd
    }
    @discardableResult static func command(_ l: LocalVM, _ c: String, _ args: [String: Any] = [:]) async -> Bool {
        await background {
            let fd = open(l); if fd < 0 { return false }
            defer { close(fd) }
            func ask(_ o: [String: Any]?) -> Bool {
                if let o, let d = try? JSONSerialization.data(withJSONObject: o) { _ = (d + Data([10])).withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) } }
                var line = [UInt8](), b: UInt8 = 0
                while read(fd, &b, 1) == 1 {
                    if b != 10 { line.append(b); continue }
                    let s = String(decoding: line, as: UTF8.self); line = []
                    if s.contains("\"error\"") { return false }
                    if s.contains("\"return\"") || s.contains("\"QMP\"") { return true }      // anything else is an event
                }
                return false
            }
            return ask(nil) && ask(["execute": "qmp_capabilities"]) && ask(["execute": c, "arguments": args])
        }
    }
    /// True once something in the VM answers as Remote Desktop. (The port itself always answers, because the engine holds it.)
    static func rdpAnswers(_ port: Int) async -> Bool {
        guard port > 0, let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return false }
        let c = NWConnection(host: "127.0.0.1", port: p, using: .tcp), q = DispatchQueue(label: "rdp.probe")
        return await withCheckedContinuation { k in
            nonisolated(unsafe) var done = false      // only touched on q
            @Sendable func end(_ ok: Bool) { if !done { done = true; c.cancel(); k.resume(returning: ok) } }
            c.stateUpdateHandler = { s in
                if case .failed = s { end(false) }
                guard case .ready = s else { return }
                c.send(content: Data([3, 0, 0, 19, 14, 0xE0, 0, 0, 0, 0, 0, 1, 0, 8, 0, 3, 0, 0, 0]), completion: .idempotent)
                c.receive(minimumIncompleteLength: 1, maximumLength: 64) { d, _, _, _ in end(d?.first == 3) }
            }
            q.asyncAfter(deadline: .now() + 3) { end(false) }
            c.start(queue: q)
        }
    }
}

extension AppModel {
    var localVMs: [VM] { locals.map { VM($0, running: localRunning.contains($0.id)) } }
    func saveLocals() { Store.save("vms.json", locals) }

    func watchLocals() {
        if locals.isEmpty { return }
        Task {
            var on = Set<String>()
            for l in locals where await Engine.isRunning(l) { on.insert(l.id) }
            for id in on.symmetricDifference(localRunning) { pendingState["local:" + id] = nil }
            if on != localRunning { localRunning = on }
        }
    }
    func newLocalVM() { if Engine.available { present(.newLocal) } else { alert("This copy of VM Deck can't run local VMs", "The part that runs them is missing. Install VM Deck again.") } }

    func createLocal(_ l: LocalVM, start: Bool) {
        log("Creating \(l.name) on this Mac...")
        Task {
            do {
                try await Engine.create(l)
                locals.append(l); saveLocals(); log("\(l.name) was created.")
                if start { startLocal(l.id, open: true) }
            } catch { log("Could not create \(l.name): \(error.localizedDescription)"); alert("Could not create \(l.name)", error.localizedDescription) }
        }
    }

    func startLocal(_ id: String, open: Bool, newWindow: Bool = false) {
        guard let i = locals.firstIndex(where: { $0.id == id }), pendingState["local:" + id] == nil else { return }
        locals[i].port = Net.freePort(); saveLocals()
        let l = locals[i], key = "local:" + id
        pendingState[key] = "starting"; log("Starting \(l.name)...")
        Task {
            do {
                try await Engine.start(l)
                localRunning.insert(id); pendingState[key] = nil
                log("\(l.name) is running." + (l.blank && !l.iso.isEmpty ? " Follow the installer in its tab." : ""))
                if open, let v = entry(key) { openConsole(v, newWindow) }
                if l.windows && l.blank { await pressKeyForInstaller(l) }
            } catch { pendingState[key] = nil; log("\(l.name): \(error.localizedDescription)"); alert("Could not start \(l.name)", error.localizedDescription) }
        }
    }
    /// Windows' disc only starts if a key is pressed in its first seconds, so do that for the user.
    private func pressKeyForInstaller(_ l: LocalVM) async {
        for _ in 0..<14 {
            await Engine.command(l, "send-key", ["keys": [["type": "qcode", "data": "ret"]]])
            try? await Task.sleep(for: .milliseconds(600))
        }
    }

    func powerLocal(_ verb: String, _ v: VM) {
        guard let l = v.local else { return }
        if verb == "start" { if v.running { log("\(v.name) is already running.") } else { startLocal(l.id, open: false) }; return }
        guard v.running else { log("\(v.name) isn't running."); return }
        pendingState[v.id] = verb == "restart" ? "restarting" : "shutting down"
        log(verb == "restart" ? "Restarting \(v.name)..." : "Shutting down \(v.name)...")
        Task {
            if verb == "restart" { await Engine.command(l, "system_reset"); pendingState[v.id] = nil; return }
            await Engine.command(l, "system_powerdown")
            for _ in 0..<45 { try? await Task.sleep(for: .seconds(2)); if await !Engine.isRunning(l) { pendingState[v.id] = nil; localRunning.remove(l.id); log("\(v.name) is off."); return } }
            pendingState[v.id] = nil
            log("\(v.name) hasn't shut down. Shut it down from inside, or right-click it and choose Force Off.")
        }
    }
    func forceOff(_ list: [VM]) {
        let t = list.filter { $0.local != nil && $0.running }
        if t.isEmpty { log("Force Off only applies to running VMs on this Mac."); return }
        guard confirm("Force off \(t.map(\.name).joined(separator: ", "))?", "This is like pulling the plug. Unsaved work in the VM is lost.", "Force Off") else { return }
        for v in t { Task { await Engine.command(v.local!, "quit"); localRunning.remove(v.local!.id); pendingState[v.id] = nil; log("\(v.name) was forced off.") } }
    }
    func deleteLocal(_ list: [VM]) {
        let t = list.filter { $0.local != nil }
        if t.isEmpty { return }
        if t.contains(where: \.running) { alert("Turn it off first", "Shut down the VM before deleting it."); return }
        guard confirm("Delete \(t.map(\.name).joined(separator: ", "))?", "The VM and everything in it moves to the Trash. It's gone for good once you empty the Trash.", "Move to Trash") else { return }
        for v in t {
            do {
                sessions.filter { $0.vm.id == v.id }.forEach { $0.close() }
                // Give the folder the VM's name, so it's recognizable in the Trash
                let named = Engine.vms.appendingPathComponent(v.name.replacingOccurrences(of: "/", with: "-") + " (VM Deck)")
                try FileManager.default.moveItem(at: v.local!.dir, to: named)
                do { try FileManager.default.trashItem(at: named, resultingItemURL: nil) } catch { try? FileManager.default.moveItem(at: named, to: v.local!.dir); throw error }
                locals.removeAll { $0.id == v.local!.id }; saveLocals(); Keychain.remove(v.id); trusted[v.id] = nil; Store.save("trusted-certificates.json", trusted)
                log("\(v.name) was moved to the Trash.")
            } catch { log("Could not delete \(v.name): \(error.localizedDescription)") }
        }
    }

    /// Remote Desktop when the VM is ready for it (it resizes and shares the clipboard); otherwise the VM's own screen.
    func connectLocal(_ v: VM, _ newWindow: Bool) {
        guard let l = v.local else { return }
        guard v.running else { startLocal(l.id, open: true, newWindow: newWindow); return }
        guard l.windows else { openConsole(v, newWindow); return }
        Task {
            if await Engine.rdpAnswers(l.port) { startRdp(v, Login(Auth: .Other, User: settings[v.id]?.User ?? ""), "127.0.0.1", l.port, nil, newWindow) }
            else { log("\(v.name) isn't ready for Remote Desktop yet, so this is its own screen."); openConsole(v, newWindow) }
        }
    }
    func openConsole(_ v: VM, _ newWindow: Bool = false) {
        if let s = sessions.first(where: { $0.vm.id == v.id && $0.isConsole }) { s.reconnect(); show(s); return }
        add(Session(app: self, console: v), newWindow)
    }
}

struct NewLocalSheet: View {
    @EnvironmentObject var app: AppModel
    @State private var l = LocalVM()
    @State private var start = true
    static let hostGB = Int(ProcessInfo.processInfo.physicalMemory >> 30), hostCores = ProcessInfo.processInfo.activeProcessorCount
    var freeGB: Int { Int(((try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0) >> 30) }
    var name: String { l.name.trimmingCharacters(in: .whitespaces) }
    var problem: String? {
        if name.isEmpty { return "Give the VM a name." }
        if app.locals.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return "A VM on this Mac already has that name." }
        if !FileManager.default.fileExists(atPath: l.iso) { return "Choose the installer image (ISO) to install from." }
        return nil
    }
    var wrongChip: Bool { let f = (l.iso as NSString).lastPathComponent.lowercased(); return ["x64", "amd64", "x86"].contains { f.contains($0) } }
    var body: some View {
        Frame(title: "New VM on this Mac", ok: "Create", width: 540, okDisabled: problem != nil || wrongChip) { l.name = name; app.createLocal(l, start: start) } content: {
            Form {
                Picker("System", selection: $l.windows) { Text("Windows 11").tag(true); Text("Linux").tag(false) }
                    .onChange(of: l.windows) { _, w in l.memoryGB = w ? 8 : 4; l.diskGB = w ? 64 : 32; l.iso = Self.findISO(windows: w) }
                TextField("Name", text: $l.name)
                HStack {
                    TextField("Installer image", text: $l.iso, prompt: Text("ARM64 ISO file"))
                    Button("Browse...") {
                        let p = NSOpenPanel(); p.message = "Choose an ARM64 installer image (.iso)"; p.allowedContentTypes = [.diskImage, .init(filenameExtension: "iso")!]
                        if p.runModal() == .OK { l.iso = p.url?.path ?? l.iso }
                    }
                }
                Link(l.windows ? "Get Windows 11 for ARM from Microsoft" : "Get Ubuntu for ARM", destination: URL(string: l.windows ? "https://www.microsoft.com/software-download/windows11arm64" : "https://ubuntu.com/download/desktop/arm64")!)
                Stepper("Memory: \(l.memoryGB) GB", value: $l.memoryGB, in: (l.windows ? 4 : 1)...max(4, Self.hostGB - 8))
                Stepper("Processor cores: \(l.cpu)", value: $l.cpu, in: (l.windows ? 2 : 1)...max(2, Self.hostCores))
                Stepper("Disk: \(l.diskGB) GB", value: $l.diskGB, in: (l.windows ? 64 : 8)...1024, step: 16)
                Toggle("Start it now and install", isOn: $start)
            }
            if wrongChip { Text("That image is for Intel PCs. This Mac needs the ARM64 version.").foregroundStyle(.red) }
            else if let p = problem { note(p) }
            note("This Mac has \(Self.hostGB) GB of memory, and \(freeGB) GB of disk space free. The disk file starts small and grows as the VM fills up." + (l.windows ? " Choose Windows 11 Pro in setup; Home can't use Remote Desktop. Windows needs its own license to be activated." : ""))
        }.onAppear { if l.iso.isEmpty { l.iso = Self.findISO(windows: true) } }
    }
    /// Newest matching ARM64 image in Downloads, to save looking for it.
    static func findISO(windows: Bool) -> String {
        let d = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let f = (try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        func date(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        return f.filter { u in let s = u.lastPathComponent.lowercased(); return s.hasSuffix(".iso") && (s.contains("arm64") || s.contains("aarch64")) && (s.hasPrefix("win") == windows) }.max { date($0) < date($1) }?.path ?? ""
    }
}
