import AppKit

/// What a session tab needs from a live screen, whichever way it's connected.
protocol RemoteScreen: NSView {
    func disconnect()
    func typeText(_ text: String)
    func sendCtrlAltDel()
    func snapshot() -> NSImage?
}
extension RDPView: RemoteScreen {}

/// The screen, keyboard and mouse of a VM on this Mac. Talks to the engine over a private socket file (the RFB protocol).
final class ConsoleView: NSView, RemoteScreen {
    var onState: ((RDPState, String) -> Void)?
    var onFullScreen: (() -> Void)?
    private(set) var state = RDPState.idle

    // MARK: Connection. `Link` owns the socket; one thread reads it, one queue writes it.

    private final class Link: @unchecked Sendable {
        let fd: Int32
        let out = DispatchQueue(label: "console.out"), lock = NSLock()
        var w = 0, h = 0, pixels = [UInt8](), dirty = false, closed = false
        init?(_ path: String) {
            fd = socket(AF_UNIX, SOCK_STREAM, 0)
            var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX)
            let size = MemoryLayout.size(ofValue: a.sun_path)
            guard path.utf8.count < size else { Darwin.close(fd); return nil }
            withUnsafeMutableBytes(of: &a.sun_path) { b in for (i, c) in path.utf8.enumerated() { b[i] = c } }
            var on: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
            let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
            if ok != 0 { Darwin.close(fd); return nil }
        }
        deinit { Darwin.close(fd) }
        func close() { lock.withLock { closed = true }; shutdown(fd, SHUT_RDWR) }
        func send(_ b: [UInt8]) {
            out.async { [self] in
                var i = 0
                b.withUnsafeBytes { p in while i < b.count { let n = Darwin.write(fd, p.baseAddress! + i, b.count - i); if n <= 0 { break }; i += n } }
            }
        }
        func read(_ n: Int) throws -> [UInt8] {
            if n == 0 { return [] }
            var b = [UInt8](repeating: 0, count: n), i = 0
            try b.withUnsafeMutableBytes { p in while i < n { let r = Darwin.read(fd, p.baseAddress! + i, n - i); if r <= 0 { throw Failure("closed") }; i += r } }
            return b
        }
        func u8() throws -> Int { Int(try read(1)[0]) }
        func u16() throws -> Int { let b = try read(2); return Int(b[0]) << 8 | Int(b[1]) }
        func u32() throws -> Int { let b = try read(4); return b.reduce(0) { $0 << 8 | Int($1) } }
        func resize(_ nw: Int, _ nh: Int) throws {
            guard nw > 0, nh > 0, nw <= 16384, nh <= 16384 else { throw Failure("The VM sent an invalid screen size.") }
            lock.withLock { w = nw; h = nh; pixels = [UInt8](repeating: 0, count: nw * nh * 4) }
        }
        func ask(_ incremental: Bool) { send([3, incremental ? 1 : 0, 0, 0, 0, 0] + be16(w) + be16(h)) }
        func image() -> CGImage? {
            let (d, iw, ih) = lock.withLock { (Data(pixels), w, h) }
            guard iw > 0, let p = CGDataProvider(data: d as CFData) else { return nil }
            return CGImage(width: iw, height: ih, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: iw * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue), provider: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
        /// Runs until the connection ends. `ready` is called once the first picture can be asked for.
        func run(ready: () -> Void, painted: () -> Void) throws {
            _ = try read(12); send(Array("RFB 003.008\n".utf8))
            let kinds = try read(try u8())
            guard kinds.contains(1) else { throw Failure("The VM's screen refused the connection.") }
            send([1]); guard try u32() == 0 else { throw Failure("The VM's screen refused the connection.") }
            send([1])
            let nw = try u16(), nh = try u16(); _ = try read(16); _ = try read(try u32())
            try resize(nw, nh)
            send([0, 0, 0, 0, 32, 24, 0, 1] + be16(255) + be16(255) + be16(255) + [16, 8, 0, 0, 0, 0])   // 32-bit BGRX
            let enc: [Int32] = [0, -223, -258]      // raw pixels, screen size changes, PC scan codes
            send([2, 0] + be16(enc.count) + enc.flatMap { be32(UInt32(bitPattern: $0)) })
            ask(false); ready()
            while true {
                switch try u8() {
                case 0:
                    _ = try u8(); var resized = false
                    for _ in 0..<(try u16()) {
                        let x = try u16(), y = try u16(), rw = try u16(), rh = try u16(), kind = Int32(bitPattern: UInt32(try u32()))
                        if kind == -223 { try resize(rw, rh); resized = true; continue }
                        if kind == -258 { continue }
                        guard kind == 0, x + rw <= w, y + rh <= h else { throw Failure("The VM sent an unexpected picture.") }
                        let d = try read(rw * rh * 4)
                        lock.withLock {
                            pixels.withUnsafeMutableBytes { p in d.withUnsafeBytes { s in
                                for r in 0..<rh where rw > 0 { memcpy(p.baseAddress! + ((y + r) * w + x) * 4, s.baseAddress! + r * rw * 4, rw * 4) }
                            } }
                        }
                    }
                    painted(); ask(!resized)
                case 1: _ = try read(3); _ = try read(try u16() * 6)
                case 2: break
                case 3: _ = try read(3); _ = try read(try u32())
                default: throw Failure("The VM's screen sent something unexpected.")
                }
            }
        }
    }
    private var link: Link?
    private var buttons: UInt8 = 0, mods = NSEvent.ModifierFlags(), cmdDown = false, cmdUsed = false, wheel: CGFloat = 0

    override init(frame f: NSRect) {
        super.init(frame: f)
        wantsLayer = true; layer?.backgroundColor = .black; layer?.contentsGravity = .resizeAspect; layerContentsRedrawPolicy = .never
    }
    required init?(coder: NSCoder) { nil }

    private func set(_ s: RDPState, _ m: String) { state = s; onState?(s, m) }
    func connect(path: String) {
        disconnect(); set(.connecting, "Opening the VM's screen...")
        guard let l = Link(path) else { set(.disconnected, "The VM's screen isn't available."); return }
        link = l
        let t = Thread { [weak self] in
            var why = "The VM was turned off."
            do {
                try l.run(ready: { DispatchQueue.main.async { if self?.link === l { self?.set(.connected, "Connected") } } }, painted: {
                    if l.lock.withLock({ let d = l.dirty; l.dirty = true; return d }) { return }
                    DispatchQueue.main.async { l.lock.withLock { l.dirty = false }; if let s = self, s.link === l { s.layer?.contents = l.image() } }
                })
            } catch { if let f = error as? Failure, f.text != "closed" { why = f.text } }
            DispatchQueue.main.async { guard let s = self, s.link === l else { return }; s.link = nil; s.set(.disconnected, why) }
        }
        t.name = "console"; t.start()
    }
    func disconnect() { let l = link; link = nil; l?.close() }
    func snapshot() -> NSImage? { link?.image().map { NSImage(cgImage: $0, size: .zero) } }

    // MARK: Mouse

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
        super.updateTrackingAreas()
    }
    private func point(_ e: NSEvent) -> (Int, Int)? {
        guard let l = link, l.w > 0, bounds.width > 0 else { return nil }
        let p = convert(e.locationInWindow, from: nil), k = min(bounds.width / CGFloat(l.w), bounds.height / CGFloat(l.h))
        let x = (p.x - (bounds.width - CGFloat(l.w) * k) / 2) / k, y = CGFloat(l.h) - (p.y - (bounds.height - CGFloat(l.h) * k) / 2) / k
        return (min(max(Int(x), 0), l.w - 1), min(max(Int(y), 0), l.h - 1))
    }
    private func mouse(_ e: NSEvent, extra: UInt8 = 0) { if let (x, y) = point(e) { link?.send([5, buttons | extra] + be16(x) + be16(y)) } }
    private func button(_ e: NSEvent, _ b: UInt8, _ down: Bool) { if down { window?.makeFirstResponder(self); buttons |= b } else { buttons &= ~b }; mouse(e) }
    override func mouseMoved(with e: NSEvent) { mouse(e) }
    override func mouseDragged(with e: NSEvent) { mouse(e) }
    override func rightMouseDragged(with e: NSEvent) { mouse(e) }
    override func otherMouseDragged(with e: NSEvent) { mouse(e) }
    override func mouseDown(with e: NSEvent) { button(e, 1, true) }
    override func mouseUp(with e: NSEvent) { button(e, 1, false) }
    override func rightMouseDown(with e: NSEvent) { button(e, 4, true) }
    override func rightMouseUp(with e: NSEvent) { button(e, 4, false) }
    override func otherMouseDown(with e: NSEvent) { button(e, 2, true) }
    override func otherMouseUp(with e: NSEvent) { button(e, 2, false) }
    override func scrollWheel(with e: NSEvent) {
        wheel += e.hasPreciseScrollingDeltas ? e.scrollingDeltaY / 20 : e.scrollingDeltaY
        while abs(wheel) >= 1 { let up = wheel > 0; mouse(e, extra: up ? 8 : 16); mouse(e); wheel += up ? -1 : 1 }
    }

    // MARK: Keyboard (same rules as Remote Desktop sessions: Command+C is Ctrl+C, Command alone opens Start)

    private enum Key { static let ctrl: UInt32 = 0x1D, shift: UInt32 = 0x2A, alt: UInt32 = 0x38, win: UInt32 = 0x15B, enter: UInt32 = 0x1C, tab: UInt32 = 0x0F, del: UInt32 = 0x153, caps: UInt32 = 0x3A }
    private func key(_ sc: UInt32, _ down: Bool) {
        guard state == .connected, sc != 0 else { return }
        let code = (sc & 0x7F) | (sc & 0x100 != 0 ? 0x80 : 0)
        link?.send([255, 0, 0, down ? 1 : 0] + be32(0) + be32(code))
    }
    private func tap(_ sc: UInt32, with m: [UInt32] = []) { m.forEach { key($0, true) }; key(sc, true); key(sc, false); m.reversed().forEach { key($0, false) } }
    override func keyDown(with e: NSEvent) { key(PCScanCode(e.keyCode), true) }
    override func keyUp(with e: NSEvent) { key(PCScanCode(e.keyCode), false) }
    override func flagsChanged(with e: NSEvent) {
        let m = e.modifierFlags.intersection(.deviceIndependentFlagsMask), d = m.symmetricDifference(mods); mods = m
        for (f, k) in [(NSEvent.ModifierFlags.shift, Key.shift), (.control, Key.ctrl), (.option, Key.alt)] where d.contains(f) { key(k, m.contains(f)) }
        if d.contains(.capsLock) { tap(Key.caps) }
        if d.contains(.command) {
            if m.contains(.command) { cmdDown = true; cmdUsed = false } else if cmdDown { cmdDown = false; if !cmdUsed { tap(Key.win) } }
        }
    }
    override func resignFirstResponder() -> Bool {
        for (f, k) in [(NSEvent.ModifierFlags.shift, Key.shift), (.control, Key.ctrl), (.option, Key.alt)] where mods.contains(f) { key(k, false) }
        mods = []; cmdDown = false
        return true
    }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard window?.firstResponder === self, state == .connected, e.type == .keyDown else { return false }
        if e.modifierFlags.contains([.control, .option]), e.keyCode == 36 { onFullScreen?(); return true }
        guard e.modifierFlags.contains(.command) else { return false }
        cmdUsed = true
        guard let k = e.charactersIgnoringModifiers?.lowercased(), k.count == 1, !"qhmw,`".contains(k) else { return false }
        tap(PCScanCode(e.keyCode), with: ["cvxazysfnpbiu".contains(k) ? Key.ctrl : Key.win])
        return true
    }
    func sendCtrlAltDel() { tap(Key.del, with: [Key.ctrl, Key.alt]) }

    /// Types text as key presses, for a US keyboard layout in the VM. Characters it doesn't have are left out.
    func typeText(_ text: String) {
        let plain = "`1234567890-=[]\\;',./", shifted = "~!@#$%^&*()_+{}|:\"<>?"
        let codes: [UInt32] = [0x29, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 0x1A, 0x1B, 0x2B, 0x27, 0x28, 0x33, 0x34, 0x35]
        let rows: [(String, UInt32)] = [("qwertyuiop", 0x10), ("asdfghjkl", 0x1E), ("zxcvbnm", 0x2C)]
        func code(_ c: Character) -> (UInt32, Bool)? {
            if c == "\n" || c == "\r\n" || c == "\r" { return (Key.enter, false) }
            if c == "\t" { return (Key.tab, false) }
            if c == " " { return (0x39, false) }
            if let i = plain.firstIndex(of: c) { return (codes[plain.distance(from: plain.startIndex, to: i)], false) }
            if let i = shifted.firstIndex(of: c) { return (codes[shifted.distance(from: shifted.startIndex, to: i)], true) }
            let l = Character(c.lowercased())
            for (r, b) in rows { if let i = r.firstIndex(of: l) { return (b + UInt32(r.distance(from: r.startIndex, to: i)), l != c) } }
            return nil
        }
        let keys = text.compactMap(code), l = link
        func next(_ i: Int) {
            guard i < keys.count, link === l else { return }
            tap(keys[i].0, with: keys[i].1 ? [Key.shift] : [])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) { next(i + 1) }
        }
        next(0)
    }
}
private func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 255), UInt8(v & 255)] }
private func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
