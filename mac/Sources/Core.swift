import Foundation
import Network
import Security

// MARK: - Data

enum Auth: String, Codable, CaseIterable { case Local, Entra, Domain, Ask, SSH, Other }
enum Route: String, Codable, CaseIterable { case Ask, Bastion, Direct, Private }

/// Same JSON fields as the Windows app's settings.json.
struct Login: Codable, Equatable {
    var Auth: Auth = .Local
    var User = ""
    var Host = ""
    var Route: Route = .Ask
    var Bastion = ""
    var SshAuth = ""      // "", Password, Key, Entra
    var KeyFile = ""

    init(Auth: Auth = .Local, User: String = "") { self.Auth = Auth; self.User = User }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func s(_ k: CodingKeys) -> String { ((try? c.decodeIfPresent(String.self, forKey: k)) ?? nil) ?? "" }
        Auth = .init(rawValue: s(.Auth)) ?? .Local; User = s(.User); Host = s(.Host)
        Route = .init(rawValue: s(.Route)) ?? .Ask
        Bastion = s(.Bastion); SshAuth = s(.SshAuth); KeyFile = s(.KeyFile)
    }
    var routeLabel: String {
        if !Host.isEmpty { return "Custom address" }
        switch Route { case .Bastion: return "Bastion"; case .Direct: return "Public IP"; case .Private: return "Private IP"; case .Ask: return "Auto" }
    }
}

struct Computer: Codable, Equatable {
    var id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    var name = "", address = ""
    var port = 3389
    var type = "RDP"       // RDP, SSH, VNC
    var user = "", sshAuth = "", keyFile = ""
}

struct VM: Identifiable, Equatable {
    var id: String          // lower-cased Azure resource ID, or "other:<id>"
    var resourceId = ""
    var name = "", rg = "", loc = "", size = "", os = "", power = "", pip = "", priv = "", comp = "", nic = ""
    var ext: [String] = []
    var subName = "", user = ""
    var other: Computer?
    var local: LocalVM?

    var sub: String { let p = resourceId.split(separator: "/"); return p.count > 1 ? String(p[1]) : "" }
    var running: Bool { other != nil || power == "VM running" }
    var state: String { other != nil ? "Other computer" : power.isEmpty ? "unknown" : power.replacingOccurrences(of: "VM ", with: "") }
    var ip: String { other.map { "\($0.address):\($0.port)" } ?? (pip.isEmpty ? priv : pip) }

    init(_ c: Computer) {
        id = "other:\(c.id)"; name = c.name; other = c; subName = "Other computers"; user = c.user
        os = c.type == "RDP" ? "Remote Desktop" : c.type
    }
    init(json j: [String: Any], sub: Subscription) {
        func s(_ k: String) -> String { j[k] as? String ?? "" }
        func first(_ k: String) -> String { s(k).split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? "" }
        resourceId = s("id"); id = resourceId.lowercased(); name = s("name"); rg = s("rg"); loc = s("loc"); size = s("size"); os = s("os"); power = s("power")
        pip = first("pip"); priv = first("priv"); comp = s("comp"); nic = s("nic"); ext = j["ext"] as? [String] ?? []
        subName = sub.name; user = sub.user
        if comp.isEmpty { comp = name }
    }
    var defaultLogin: Login {
        if os == "Linux" { return Login(Auth: .SSH) }
        return Login(Auth: ext.contains { $0.contains("AADLoginForWindows") } ? .Entra : .Local)
    }
}

struct Subscription { var id = "", name = "", user = "", tenant = "" }
struct Bastion: Identifiable, Equatable {
    var id = "", name = "", rg = "", sku = ""
    var tunnel = false
    var vnet = "", sub = ""
    var usable: Bool { ["Standard", "Premium"].contains(sku) && tunnel }
}

// MARK: - Azure CLI

struct AzResult { var code: Int32; var out: String; var err: String; var ok: Bool { code == 0 } }

/// Limits how many az processes run at once.
actor Gate {
    private var free: Int, waiting: [CheckedContinuation<Void, Never>] = []
    init(_ n: Int) { free = n }
    func enter() async { if free > 0 { free -= 1 } else { await withCheckedContinuation { waiting.append($0) } } }
    func leave() { if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() } }
}

enum Az {
    static let gate = Gate(6)
    static var path: String? = {
        if let p = ProcessInfo.processInfo.environment["AZVMDECK_AZ"] { return p }
        return ["/opt/homebrew/bin/az", "/usr/local/bin/az", NSHomeDirectory() + "/.local/bin/az", "/usr/bin/az"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }()
    static var env: [String: String] = {
        var e = ProcessInfo.processInfo.environment
        e["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + NSHomeDirectory() + "/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        // Set for this app's az calls only, so the user's own az settings stay as they are
        e["AZURE_EXTENSION_USE_DYNAMIC_INSTALL"] = "yes_without_prompt"
        e["AZURE_CORE_LOGIN_EXPERIENCE_V2"] = "off"
        e["AZURE_CORE_NO_COLOR"] = "true"
        return e
    }()

    /// Starts az without a shell. onText receives output and error text as it arrives.
    static func start(_ args: [String], onText: @escaping (String) -> Void, onExit: @escaping (Int32) -> Void) throws -> Process {
        guard let path else { throw CocoaError(.fileNoSuchFile) }
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: path); p.arguments = args; p.environment = env
        p.standardInput = FileHandle.nullDevice; p.standardOutput = pipe; p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else if let s = String(data: d, encoding: .utf8) { DispatchQueue.main.async { onText(s) } }
        }
        p.terminationHandler = { q in DispatchQueue.main.async { onExit(q.terminationStatus) } }
        try p.run()
        return p
    }

    static func run(_ args: [String]) async -> AzResult {
        guard let path else { return AzResult(code: 127, out: "", err: "Azure CLI (az) not found.") }
        await gate.enter()
        let r: AzResult = await withCheckedContinuation { k in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process(), o = Pipe(), e = Pipe()
                p.executableURL = URL(fileURLWithPath: path); p.arguments = args; p.environment = env
                p.standardInput = FileHandle.nullDevice; p.standardOutput = o; p.standardError = e
                do { try p.run() } catch { k.resume(returning: AzResult(code: 126, out: "", err: error.localizedDescription)); return }
                var ed = Data()
                let g = DispatchGroup()
                DispatchQueue.global().async(group: g) { ed = e.fileHandleForReading.readDataToEndOfFile() }
                let od = o.fileHandleForReading.readDataToEndOfFile()
                g.wait(); p.waitUntilExit()
                k.resume(returning: AzResult(code: p.terminationStatus, out: String(decoding: od, as: UTF8.self), err: String(decoding: ed, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
        await gate.leave()
        return r
    }
    static func json(_ args: [String]) async -> (rows: [[String: Any]], result: AzResult) {
        let r = await run(args + ["-o", "json"])
        let rows = (try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) as? [[String: Any]]
        return (rows ?? [], r)
    }

    static func subscriptions() async -> [Subscription] {
        let (rows, _) = await json(["account", "list", "--all", "--query", "[?state=='Enabled'].{id:id,name:name,user:user.name,tenant:tenantId}"])
        return rows.map { Subscription(id: $0["id"] as? String ?? "", name: $0["name"] as? String ?? "", user: $0["user"] as? String ?? "", tenant: $0["tenant"] as? String ?? "") }
    }
    static func vms(_ s: Subscription) async -> (vms: [VM], error: String?) {
        let q = "[].{id:id,name:name,rg:resourceGroup,loc:location,size:hardwareProfile.vmSize,os:storageProfile.osDisk.osType,power:powerState,pip:publicIps,priv:privateIps,comp:osProfile.computerName,ext:resources[].id,nic:networkProfile.networkInterfaces[0].id}"
        let (rows, r) = await json(["vm", "list", "-d", "--subscription", s.id, "--query", q])
        return r.ok ? (rows.map { VM(json: $0, sub: s) }, nil) : ([], r.err)
    }
    static func bastions() async -> [Bastion] {
        let subs = await subscriptions()
        return await withTaskGroup(of: [Bastion].self) { g in
            for s in subs {
                g.addTask {
                    let (rows, _) = await json(["network", "bastion", "list", "--subscription", s.id, "--query", "[].{id:id,name:name,rg:resourceGroup,sku:sku.name,tunnel:enableTunneling,subnet:ipConfigurations[0].subnet.id}"])
                    return rows.map { j in
                        var b = Bastion()
                        b.id = j["id"] as? String ?? ""; b.name = j["name"] as? String ?? ""; b.rg = j["rg"] as? String ?? ""; b.sku = j["sku"] as? String ?? ""
                        b.tunnel = j["tunnel"] as? Bool ?? false; b.vnet = vnet(j["subnet"] as? String ?? ""); b.sub = s.id
                        return b
                    }
                }
            }
            return await g.reduce(into: []) { $0 += $1 }
        }
    }
    static func vnet(_ subnet: String) -> String { (subnet.range(of: "/subnets/").map { String(subnet[..<$0.lowerBound]) } ?? subnet).lowercased() }

    static func findBastion(for v: VM, want: String, all: [Bastion]) async -> Result<Bastion, Failure> {
        var pick: Bastion?
        if !want.isEmpty { pick = all.first { $0.id == want } }
        else if !v.nic.isEmpty && !all.isEmpty {
            let sn = await run(["network", "nic", "show", "--ids", v.nic, "--query", "ipConfigurations[0].subnet.id", "-o", "tsv"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
            let net = vnet(sn)
            if !net.isEmpty {
                pick = all.first { $0.vnet == net }
                if pick == nil {
                    let peers = await run(["network", "vnet", "show", "--ids", net, "--query", "virtualNetworkPeerings[].remoteVirtualNetwork.id", "-o", "tsv"]).out.lowercased().split(whereSeparator: \.isNewline).map(String.init)
                    pick = all.first { peers.contains($0.vnet) }
                }
            }
        }
        guard let b = pick else {
            return .failure(Failure(all.isEmpty ? "No Azure Bastion was found in the subscriptions you can access." : "No Azure Bastion was found in this VM's network or a peered network. Pick one under Connection Settings."))
        }
        guard b.usable else { return .failure(Failure("Bastion '\(b.name)' can't be used from an app: it needs the Standard SKU or higher with 'Native client support' turned on (portal: the Bastion > Configuration).")) }
        return .success(b)
    }
}

struct Failure: LocalizedError { let text: String; init(_ t: String) { text = t }; var errorDescription: String? { text } }

// MARK: - Network

enum Net {
    /// True if a TCP connection opens within the time limit.
    static func reachable(_ host: String, _ port: Int, seconds: Double = 2.5) async -> Bool {
        guard !host.isEmpty, let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return false }
        let c = NWConnection(host: NWEndpoint.Host(host), port: p, using: .tcp), q = DispatchQueue(label: "probe")
        return await withCheckedContinuation { k in
            nonisolated(unsafe) var done = false   // only touched on q
            @Sendable func end(_ ok: Bool) { if !done { done = true; c.cancel(); k.resume(returning: ok) } }
            c.stateUpdateHandler = { s in switch s { case .ready: end(true); case .failed: end(false); default: break } }
            q.asyncAfter(deadline: .now() + seconds) { end(false) }
            c.start(queue: q)
        }
    }
    static func freePort() -> Int {
        let s = socket(AF_INET, SOCK_STREAM, 0); defer { close(s) }
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var n = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(s, $0, n); _ = getsockname(s, $0, &n) } }
        return Int(UInt16(bigEndian: a.sin_port))
    }
}

// MARK: - Storage

enum Store {
    static let dir: URL = {
        let u = ProcessInfo.processInfo.environment["AZVMDECK_DATA"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AzureVmDeck")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return u
    }()
    static func load<T: Decodable>(_ f: String, _ def: T) -> T {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(f)) else { return def }
        return (try? JSONDecoder().decode(T.self, from: d)) ?? def
    }
    static func save<T: Encodable>(_ f: String, _ v: T) {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? e.encode(v).write(to: dir.appendingPathComponent(f), options: .atomic)
    }
}

/// Saved passwords live in the user's login keychain.
enum Keychain {
    // Kept from the old name, so passwords saved before the rename still work
    static let service = ProcessInfo.processInfo.environment["AZVMDECK_DATA"] == nil ? "Azure VM Deck" : "Azure VM Deck (test)"
    private static func q(_ key: String) -> [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: key] }
    static func get(_ key: String) -> (user: String, password: String)? {
        var r: CFTypeRef?
        guard SecItemCopyMatching(q(key).merging([kSecReturnData: true]) { $1 } as CFDictionary, &r) == errSecSuccess, let d = r as? Data,
              let o = try? JSONDecoder().decode([String].self, from: d), o.count == 2 else { return nil }
        return (o[0], o[1])
    }
    @discardableResult static func set(_ key: String, user: String, password: String) -> Bool {
        remove(key)
        guard let d = try? JSONEncoder().encode([user, password]) else { return false }
        return SecItemAdd(q(key).merging([kSecValueData: d, kSecAttrLabel: "VM Deck"]) { $1 } as CFDictionary, nil) == errSecSuccess
    }
    static func remove(_ key: String) { SecItemDelete(q(key) as CFDictionary) }
}

func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
