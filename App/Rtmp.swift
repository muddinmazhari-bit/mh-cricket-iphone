import Foundation
import Network

/// Carries a value out of a callback.
final class Box<T>: @unchecked Sendable { var v: T; init(_ v: T) { self.v = v } }

struct LiveError: Error { let text: String; init(_ t: String) { text = t } }

/// Values of the AMF0 format that RTMP commands are written in.
indirect enum Amf {
    case number(Double), bool(Bool), string(String), object([(String, Amf)]), array([(String, Amf)]), null

    func write(_ d: inout Data) {
        switch self {
        case .number(let v): d.append(0); d.be64(v.bitPattern)
        case .bool(let b): d.append(1); d.append(b ? 1 : 0)
        case .string(let s): d.append(2); Amf.text(s, &d)
        case .object(let l): d.append(3); Amf.list(l, &d)
        case .array(let l): d.append(8); d.be32(UInt32(l.count)); Amf.list(l, &d)
        case .null: d.append(5)
        }
    }
    private static func text(_ s: String, _ d: inout Data) { let b = Data(s.utf8); d.be16(UInt16(b.count)); d.append(b) }
    private static func list(_ l: [(String, Amf)], _ d: inout Data) { for (k, v) in l { text(k, &d); v.write(&d) }; d.be16(0); d.append(9) }

    static func parse(_ data: Data) -> [Amf] {
        var r = Reader(b: [UInt8](data)), o: [Amf] = []
        while r.left > 0, let v = r.value() { o.append(v) }
        return o
    }
    var text: String? { if case .string(let s) = self { return s }; return nil }
    var number: Double? { if case .number(let n) = self { return n }; return nil }
    func field(_ k: String) -> String { switch self { case .object(let l), .array(let l): return l.first { $0.0 == k }?.1.text ?? ""; default: return "" } }

    struct Reader {
        let b: [UInt8]; var p = 0
        init(b: [UInt8]) { self.b = b }
        var left: Int { b.count - p }
        mutating func int(_ n: Int) -> UInt64? { guard left >= n else { return nil }; var v: UInt64 = 0; for _ in 0..<n { v = v << 8 | UInt64(b[p]); p += 1 }; return v }
        mutating func str(_ n: Int) -> String? { guard left >= n else { return nil }; defer { p += n }; return String(decoding: b[p..<(p + n)], as: UTF8.self) }
        mutating func pairs() -> [(String, Amf)]? {
            var o: [(String, Amf)] = []
            while true {
                guard let n = int(2), let k = str(Int(n)) else { return nil }
                if k.isEmpty { _ = int(1); return o }
                guard let v = value() else { return nil }
                o.append((k, v))
            }
        }
        mutating func value() -> Amf? {
            guard let t = int(1) else { return nil }
            switch t {
            case 0: guard let v = int(8) else { return nil }; return .number(Double(bitPattern: v))
            case 1: guard let v = int(1) else { return nil }; return .bool(v != 0)
            case 2: guard let n = int(2), let s = str(Int(n)) else { return nil }; return .string(s)
            case 3: guard let l = pairs() else { return nil }; return .object(l)
            case 8: _ = int(4); guard let l = pairs() else { return nil }; return .array(l)
            case 10:
                guard let n = int(4) else { return nil }
                var l: [(String, Amf)] = []
                for i in 0..<Int(min(n, 10000)) { guard let v = value() else { return nil }; l.append((String(i), v)) }
                return .array(l)
            case 11: guard let v = int(8) else { return nil }; _ = int(2); return .number(Double(bitPattern: v))
            case 12: guard let n = int(4), let s = str(Int(n)) else { return nil }; return .string(s)
            case 5, 6: return .null
            default: return nil
            }
        }
    }
}

extension Data {
    mutating func be16(_ v: UInt16) { append(UInt8(v >> 8)); append(UInt8(v & 255)) }
    mutating func be24(_ v: Int) { append(UInt8((v >> 16) & 255)); append(UInt8((v >> 8) & 255)); append(UInt8(v & 255)) }
    mutating func be32(_ v: UInt32) { be16(UInt16(v >> 16)); be16(UInt16(v & 0xFFFF)) }
    mutating func be64(_ v: UInt64) { be32(UInt32(v >> 32)); be32(UInt32(v & 0xFFFF_FFFF)) }
}

/// Sends H.264 and AAC to Facebook or YouTube over RTMPS.
final class Rtmp {
    private struct Message { let type: Int; let body: Data }
    private struct Incoming { var len = 0, type = 0, ext = false, buf = Data() }

    private let host: String, app: String, key: String, tc: String, port: UInt16, tls: Bool
    private let onOpen: () -> Void, onFail: (String) -> Void
    private var conn: NWConnection?
    private let io = DispatchQueue(label: "rtmp.io"), out = DispatchQueue(label: "rtmp.out")
    private let lock = NSLock()
    private var chunk = 128, inChunk = 128, stream = 1, got = 0, acked = 0, window = 2_500_000
    private var chunks: [Int: Incoming] = [:]
    private var opened = false, over = false, needKey = true, audioSent = false, pending = 0
    private var lastKey: Data?, lastTime = 0
    private(set) var sent = 0
    var videoHeader: Data?, audioHeader: Data?

    init(address: String, key: String, onOpen: @escaping () -> Void, onFail: @escaping (String) -> Void) throws {
        var u = address.trimmingCharacters(in: .whitespaces)
        while u.hasSuffix("/") { u.removeLast() }
        let low = u.lowercased()
        guard low.hasPrefix("rtmps://") || low.hasPrefix("rtmp://") else { throw LiveError("The address must start with rtmps://") }
        tls = low.hasPrefix("rtmps://")
        let rest = String(u.dropFirst(tls ? 8 : 7))
        guard let s = rest.firstIndex(of: "/") else { throw LiveError("The address is not complete") }
        let hp = String(rest[..<s]), path = String(rest[rest.index(after: s)...])
        let parts = hp.split(separator: ":")
        host = parts.first.map(String.init) ?? hp
        port = parts.count > 1 ? (UInt16(parts[1]) ?? 443) : (tls ? 443 : 1935)
        app = path
        self.key = key
        tc = (tls ? "rtmps://" : "rtmp://") + hp + "/" + path
        self.onOpen = onOpen
        self.onFail = onFail
        if path.isEmpty || key.isEmpty { throw LiveError("Enter the stream key") }
    }

    var waiting: Int { lock.lock(); defer { lock.unlock() }; return pending }
    private var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return opened && !over }
    private var isOver: Bool { lock.lock(); defer { lock.unlock() }; return over }

    func start(width: Int, height: Int, bitrate: Int, rate: Int) {
        Thread.detachNewThread { [self] in
            do {
                try connect(width, height, bitrate, rate)
                lock.lock(); opened = true; lock.unlock()
                if !isOver { onOpen() }
                while !isOver {
                    if let m = try read(timeout: nil), m.type == 20, Amf.parse(m.body).last?.field("level") == "error" { throw LiveError("The server stopped the stream") }
                }
            } catch let e as LiveError { fail(e.text) } catch { fail("The connection was lost") }
        }
    }
    private func fail(_ why: String) {
        lock.lock(); let first = !over; over = true; lock.unlock()
        conn?.cancel()
        if first { onFail(why) }
    }
    func stop() {
        lock.lock(); let was = over; let live = opened; over = true; lock.unlock()
        if was { return }
        if live { command(3, 0, [.string("FCUnpublish"), .number(6), .null, .string(key)]); command(3, 0, [.string("deleteStream"), .number(7), .null, .number(Double(stream))]) }
        let c = conn
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { c?.cancel() }
    }

    // MARK: connection

    private func connect(_ w: Int, _ h: Int, _ bitrate: Int, _ rate: Int) throws {
        let p: NWParameters
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 12
        p = tls ? NWParameters(tls: NWProtocolTLS.Options(), tcp: tcp) : NWParameters(tls: nil, tcp: tcp)
        guard let np = NWEndpoint.Port(rawValue: port) else { throw LiveError("The port number is wrong") }
        let c = NWConnection(host: NWEndpoint.Host(host), port: np, using: p)
        conn = c
        let ready = DispatchSemaphore(value: 0)
        let ok = Box(false), signalled = Box(false)
        c.stateUpdateHandler = { s in
            switch s {
            case .ready: ok.v = true; if !signalled.v { signalled.v = true; ready.signal() }
            case .failed, .cancelled: if !signalled.v { signalled.v = true; ready.signal() }
            default: break
            }
        }
        c.start(queue: io)
        if ready.wait(timeout: .now() + 15) == .timedOut || !ok.v { throw LiveError("No internet, or the server did not answer") }

        var c1 = Data(count: 8)
        for _ in 0..<1528 { c1.append(UInt8.random(in: 0...255)) }
        raw(Data([3]) + c1)
        if try take(1, 15)[0] != 3 { throw LiveError("The server does not speak RTMP") }
        let s1 = try take(1536, 15)
        raw(Data(s1))
        _ = try take(1536, 15)
        got = 3073
        var size = Data(); size.be32(4096)
        send(2, 0, 1, 0, size)
        out.sync { chunk = 4096 }
        command(3, 0, [.string("connect"), .number(1), .object([("app", .string(app)), ("type", .string("nonprivate")), ("flashVer", .string("FMLE/3.0 (compatible; MHCricket)")), ("tcUrl", .string(tc))])])
        _ = try reply(1)
        command(3, 0, [.string("releaseStream"), .number(2), .null, .string(key)])
        command(3, 0, [.string("FCPublish"), .number(3), .null, .string(key)])
        command(3, 0, [.string("createStream"), .number(4), .null])
        let r = try reply(4)
        if r.count > 3, let n = r[3].number { stream = Int(n) }
        command(4, stream, [.string("publish"), .number(5), .null, .string(key), .string("live")])
        let end = Date().addingTimeInterval(15)
        while true {
            if Date() > end { throw LiveError("The server did not accept the stream") }
            guard let m = try read(timeout: 15), m.type == 20 else { continue }
            let a = Amf.parse(m.body)
            guard a.first?.text == "onStatus", let i = a.last else { continue }
            let code = i.field("code")
            if code.hasPrefix("NetStream.Publish.Start") { break }
            if i.field("level") == "error" || code.contains("BadName") || code.contains("Denied") { throw LiveError("The stream key was refused") }
        }
        var d = Data()
        for v in [Amf.string("@setDataFrame"), .string("onMetaData"), .array([("width", .number(Double(w))), ("height", .number(Double(h))), ("framerate", .number(30)), ("videocodecid", .number(7)), ("videodatarate", .number(Double(bitrate) / 1000)), ("audiocodecid", .number(10)), ("audiodatarate", .number(96)), ("audiosamplerate", .number(Double(rate))), ("audiosamplesize", .number(16)), ("stereo", .bool(false)), ("encoder", .string("MH Cricket Live"))])] { v.write(&d) }
        send(4, stream, 18, 0, d)
    }
    private func reply(_ id: Double) throws -> [Amf] {
        let end = Date().addingTimeInterval(15)
        while Date() < end {
            guard let m = try read(timeout: 15), m.type == 20 else { continue }
            let a = Amf.parse(m.body)
            guard a.count > 1, a[1].number == id else { continue }
            if a[0].text == "_result" { return a }
            if a[0].text == "_error" { throw LiveError("The server refused the connection") }
        }
        throw LiveError("The server did not answer")
    }

    // MARK: media

    /// One picture with 4-byte lengths, as the encoder gives it.
    func video(_ d: Data, key isKey: Bool, time: Int) {
        guard isOpen, let head = videoHeader else { return }
        lock.lock()
        if pending > 1_200_000 { needKey = true } // on a slow connection whole groups of pictures are left out
        if needKey && !isKey { lock.unlock(); return }
        let first = needKey
        needKey = false
        lastTime = time
        lock.unlock()
        if first { send(6, stream, 9, time, Data([0x17, 0, 0, 0, 0]) + head) }
        let b = Data([isKey ? 0x17 : 0x27, 1, 0, 0, 0]) + d
        if isKey { lock.lock(); lastKey = b; lock.unlock() }
        send(6, stream, 9, time, b)
    }
    func audio(_ d: Data, time: Int) {
        guard isOpen, let head = audioHeader else { return }
        lock.lock(); let first = !audioSent; audioSent = true; lock.unlock()
        if first { send(5, stream, 8, time, Data([0xAF, 0]) + head) }
        send(5, stream, 8, time, Data([0xAF, 1]) + d)
    }
    /// While the app is in the background the last picture keeps the live video open.
    func still(time: Int) {
        lock.lock(); let b = lastKey; let t = max(time, lastTime + 1); lastTime = t; needKey = true; lock.unlock()
        if isOpen, let b = b { send(6, stream, 9, t, b) }
    }

    // MARK: chunks

    private func command(_ cs: Int, _ st: Int, _ v: [Amf]) { var d = Data(); v.forEach { $0.write(&d) }; send(cs, st, 20, 0, d) }
    private func raw(_ d: Data) { conn?.send(content: d, completion: .contentProcessed { _ in }) }
    private func send(_ cs: Int, _ st: Int, _ type: Int, _ time: Int, _ body: Data) {
        lock.lock(); pending += body.count; lock.unlock()
        out.async { [self] in
            let ext = time >= 0xFFFFFF
            var d = Data(capacity: body.count + body.count / chunk + 24)
            d.append(UInt8(cs)); d.be24(ext ? 0xFFFFFF : time); d.be24(body.count); d.append(UInt8(type))
            for i in 0..<4 { d.append(UInt8((st >> (8 * i)) & 255)) }
            if ext { d.be32(UInt32(truncatingIfNeeded: time)) }
            var p = body.startIndex
            while p < body.endIndex {
                if p > body.startIndex { d.append(UInt8(0xC0 | cs)); if ext { d.be32(UInt32(truncatingIfNeeded: time)) } }
                let e = min(p + chunk, body.endIndex)
                d.append(body[p..<e])
                p = e
            }
            conn?.send(content: d, completion: .contentProcessed { [weak self] _ in
                guard let self = self else { return }
                self.lock.lock(); self.pending -= body.count; self.sent += body.count; self.lock.unlock()
            })
        }
    }
    private func take(_ n: Int, _ timeout: Double?) throws -> [UInt8] {
        if n == 0 { return [] }
        guard let c = conn else { throw LiveError("The connection was lost") }
        let s = DispatchSemaphore(value: 0)
        let r = Box<Data?>(nil)
        c.receive(minimumIncompleteLength: n, maximumLength: n) { d, _, _, _ in r.v = d; s.signal() }
        if let t = timeout { if s.wait(timeout: .now() + t) == .timedOut { throw LiveError("The server did not answer") } } else { s.wait() }
        guard let d = r.v, d.count == n else { throw LiveError("The connection was lost") }
        got += n
        return [UInt8](d)
    }
    private func read(timeout: Double?) throws -> Message? {
        func num(_ b: [UInt8]) -> Int { b.reduce(0) { $0 << 8 | Int($1) } }
        let b = Int(try take(1, timeout)[0]), fmt = b >> 6
        var id = b & 63
        if id == 0 { id = 64 + Int(try take(1, timeout)[0]) } else if id == 1 { let x = try take(2, timeout); id = 64 + Int(x[0]) + Int(x[1]) << 8 }
        var c = chunks[id] ?? Incoming()
        if fmt < 3 {
            let t = num(try take(3, timeout))
            if fmt < 2 { c.len = num(try take(3, timeout)); c.type = Int(try take(1, timeout)[0]) }
            if fmt == 0 { _ = try take(4, timeout) }
            c.ext = t == 0xFFFFFF
            if c.ext { _ = try take(4, timeout) }
            if c.len > 4_000_000 { throw LiveError("Unexpected data from the server") }
        } else if c.ext { _ = try take(4, timeout) }
        c.buf.append(contentsOf: try take(min(inChunk, c.len - c.buf.count), timeout))
        if got - acked > window / 2 { acked = got; var d = Data(); d.be32(UInt32(truncatingIfNeeded: got)); send(2, 0, 3, 0, d) }
        if c.buf.count < c.len { chunks[id] = c; return nil }
        let m = Message(type: c.type, body: c.buf), v = [UInt8](c.buf)
        c.buf = Data()
        chunks[id] = c
        if m.type == 1, v.count >= 4 { inChunk = max(1, num(Array(v[0..<4])) & 0x7FFFFFFF) }
        else if m.type == 5, v.count >= 4 { window = max(100_000, num(Array(v[0..<4]))) }
        else if m.type == 6, v.count >= 4 { window = max(100_000, num(Array(v[0..<4]))); var d = Data(); d.be32(UInt32(window)); send(2, 0, 5, 0, d) }
        else if m.type == 4, v.count >= 6, v[1] == 6 { send(2, 0, 4, 0, Data([0, 7]) + Data(v[2..<6])) }
        return m
    }
}
