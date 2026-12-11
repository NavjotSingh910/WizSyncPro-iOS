import Foundation
#if canImport(Darwin)
import Darwin
private let udpType = SOCK_DGRAM
#else
import Glibc
private let udpType = Int32(SOCK_DGRAM.rawValue)
#endif

let wizPort: UInt16 = 38899

/// JSON commands understood by WiZ bulbs (local UDP API).
enum WizJSON {
    static let normalWhite = #"{"method":"setPilot","params":{"state":true,"temp":4000,"dimming":80}}"#
    static let off = #"{"method":"setState","params":{"state":false}}"#
    static let getPilot = #"{"method":"getPilot","params":{}}"#
    static let systemConfig = #"{"method":"getSystemConfig","params":{}}"#

    static func color(_ r: Int, _ g: Int, _ b: Int, dim: Int, w: Int = 0) -> String {
        var rr = max(0, min(255, r)), gg = max(0, min(255, g))
        let bb = max(0, min(255, b)), ww = max(0, min(255, w))
        if rr == 0 && gg == 0 && bb == 0 && ww == 0 { rr = 10; gg = 4 } // WiZ rejects all-zero
        let d = max(10, min(100, dim))
        let wPart = ww > 0 ? ",\"w\":\(ww)" : ""
        return "{\"method\":\"setPilot\",\"params\":{\"state\":true,\"r\":\(rr),\"g\":\(gg),\"b\":\(bb)\(wPart),\"dimming\":\(d)}}"
    }

    static func temp(_ kelvin: Int, dim: Int) -> String {
        "{\"method\":\"setPilot\",\"params\":{\"state\":true,\"temp\":\(max(2200, min(6500, kelvin))),\"dimming\":\(max(10, min(100, dim)))}}"
    }

    static func scene(_ id: Int, speed: Int, dim: Int) -> String {
        "{\"method\":\"setPilot\",\"params\":{\"state\":true,\"sceneId\":\(id),\"speed\":\(max(20, min(200, speed))),\"dimming\":\(max(10, min(100, dim)))}}"
    }

    /// Command that puts a bulb back into the state getPilot reported.
    static func restore(_ r: [String: Any]?) -> String {
        guard let r = r else { return normalWhite }
        if let state = r["state"] as? Bool, state == false { return off }
        let dim = r["dimming"] as? Int ?? 80
        if let scene = r["sceneId"] as? Int, scene > 0, scene != 1000 {
            return Self.scene(scene, speed: r["speed"] as? Int ?? 100, dim: dim)
        }
        if let t = r["temp"] as? Int { return temp(t, dim: dim) }
        if let rr = r["r"] as? Int {
            return color(rr, r["g"] as? Int ?? 0, r["b"] as? Int ?? 0, dim: dim, w: r["w"] as? Int ?? 0)
        }
        return normalWhite
    }

    static let scenes: [(Int, String)] = [
        (4, "Party"), (26, "Club"), (31, "Pulse"), (5, "Fireplace"), (29, "Candlelight"),
        (1, "Ocean"), (3, "Sunset"), (2, "Romance"), (6, "Cozy"), (7, "Forest"),
        (23, "Deep dive"), (24, "Jungle"), (25, "Mojito"), (8, "Pastel"), (18, "TV time"),
        (16, "Relax"), (15, "Focus"), (14, "Night light"), (27, "Christmas"), (28, "Halloween")
    ]
}

/// Minimal blocking UDP socket (BSD sockets work in both the app and the broadcast extension).
final class UDPSocket {
    private let fd: Int32

    init?(broadcast: Bool = false) {
        fd = socket(AF_INET, udpType, 0)
        if fd < 0 { return nil }
        if broadcast {
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        }
    }

    deinit { close() }

    private var closed = false
    func close() {
        if !closed {
            closed = true
            #if canImport(Darwin)
            Darwin.close(fd)
            #else
            Glibc.close(fd)
            #endif
        }
    }

    @discardableResult
    func send(_ text: String, to ip: String, port: UInt16 = wizPort) -> Bool {
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return false }
        let bytes = Array(text.utf8)
        let sent = withUnsafePointer(to: &addr) { ptr -> Int in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bytes.withUnsafeBufferPointer { buf in
                    sendto(fd, buf.baseAddress, buf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return sent == bytes.count
    }

    /// Waits up to timeoutMs for one datagram. Returns (text, sender IP).
    func receive(timeoutMs: Int) -> (String, String)? {
        var tv = timeval()
        tv.tv_sec = numericCast(timeoutMs / 1000)
        tv.tv_usec = numericCast((timeoutMs % 1000) * 1000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buf = [UInt8](repeating: 0, count: 2048)
        var from = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &from) { ptr -> Int in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                recvfrom(fd, &buf, buf.count, 0, sa, &len)
            }
        }
        if n <= 0 { return nil }
        var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &from.sin_addr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
        let text = String(decoding: buf[0..<n], as: UTF8.self)
        return (text, String(cString: ipBuf))
    }
}

/// One bulb during a sync: newest command wins, max ~9 packets/s, and watches for replies.
final class BulbLink {
    let id: String
    let role: Int
    let name: String
    private(set) var ip: String
    private let lock = NSLock()
    private let queue: DispatchQueue
    private var pending: String?
    private var scheduled = false
    private var lastSend: TimeInterval = 0
    private let sock: UDPSocket?
    private var closed = false
    private(set) var lastReply: TimeInterval = 0
    private var awaitingSince: TimeInterval = 0
    static let minInterval: TimeInterval = 0.11

    init(bulb: Bulb) {
        id = bulb.id; role = bulb.role; name = bulb.name; ip = bulb.ip
        queue = DispatchQueue(label: "wiz.link.\(bulb.id)")
        sock = UDPSocket()
        Thread.detachNewThread { [weak self] in self?.receiveLoop() }
    }

    private func receiveLoop() {
        while true {
            lock.lock(); let done = closed; lock.unlock()
            if done { return }
            if sock?.receive(timeoutMs: 500) != nil {
                lock.lock(); lastReply = now(); awaitingSince = 0; lock.unlock()
            }
        }
    }

    func send(_ json: String) {
        lock.lock()
        pending = json
        if scheduled || closed { lock.unlock(); return }
        scheduled = true
        let wait = max(0, BulbLink.minInterval - (now() - lastSend))
        lock.unlock()
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.flush() }
    }

    private func flush() {
        lock.lock()
        guard let json = pending, !closed else { scheduled = false; lock.unlock(); return }
        pending = nil
        scheduled = false
        let target = ip
        lastSend = now()
        if awaitingSince == 0 { awaitingSince = lastSend }
        lock.unlock()
        sock?.send(json, to: target)
    }

    func updateIP(_ newIP: String) {
        lock.lock(); ip = newIP; awaitingSince = 0; lock.unlock()
    }

    /// True after 3.5 s of sending without any reply.
    var isUnresponsive: Bool {
        lock.lock(); defer { lock.unlock() }
        return awaitingSince != 0 && now() - awaitingSince > 3.5
    }

    var needsKeepalive: Bool {
        lock.lock(); defer { lock.unlock() }
        return now() - lastSend > 4
    }

    func close() {
        lock.lock(); closed = true; lock.unlock()
        sock?.close()
    }

    private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
}

struct FoundBulb: Equatable {
    let ip: String
    let mac: String
}

enum WizClient {
    /// One request/reply on its own socket (blocking — call off the main thread).
    static func requestSync(_ ip: String, _ json: String, timeoutMs: Int = 900) -> String? {
        guard let s = UDPSocket() else { return nil }
        defer { s.close() }
        guard s.send(json, to: ip) else { return nil }
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            let left = Int(deadline.timeIntervalSinceNow * 1000)
            guard left > 0, let (text, from) = s.receive(timeoutMs: left) else { return nil }
            if from == ip { return text }
        }
        return nil
    }

    static func request(_ ip: String, _ json: String, timeoutMs: Int = 900) async -> String? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: requestSync(ip, json, timeoutMs: timeoutMs))
            }
        }
    }

    static func parseResult(_ text: String?) -> [String: Any]? {
        guard let text = text, let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["result"] as? [String: Any]
    }

    static func getPilotSync(_ ip: String) -> [String: Any]? { parseResult(requestSync(ip, WizJSON.getPilot, timeoutMs: 800)) }
    static func getPilot(_ ip: String) async -> [String: Any]? { parseResult(await request(ip, WizJSON.getPilot, timeoutMs: 800)) }
    static func getMac(_ ip: String) async -> String? {
        (parseResult(await request(ip, WizJSON.systemConfig)))?["mac"] as? String
    }

    /// Sends to all bulbs in parallel, returns how many replied.
    static func sendToAll(_ ips: [String], _ json: String) async -> Int {
        await withTaskGroup(of: Bool.self) { group in
            for ip in ips { group.addTask { await request(ip, json, timeoutMs: 800) != nil } }
            var ok = 0
            for await r in group where r { ok += 1 }
            return ok
        }
    }

    static func identify(_ ip: String) async {
        let prev = await getPilot(ip)
        for _ in 0..<2 {
            _ = await request(ip, WizJSON.color(255, 255, 255, dim: 100), timeoutMs: 400)
            try? await Task.sleep(nanoseconds: 350_000_000)
            _ = await request(ip, WizJSON.off, timeoutMs: 400)
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        _ = await request(ip, WizJSON.restore(prev), timeoutMs: 600)
    }

    /// Finds bulbs by asking every address on the Wi-Fi subnet (works without Apple's
    /// multicast entitlement), plus a broadcast for systems that allow it.
    static func discoverSync(timeoutMs: Int = 2500) -> [FoundBulb] {
        guard let s = UDPSocket(broadcast: true) else { return [] }
        defer { s.close() }
        let targets = subnetHosts()
        for ip in targets { s.send(WizJSON.systemConfig, to: ip) }
        s.send(WizJSON.systemConfig, to: "255.255.255.255")
        var found: [String: FoundBulb] = [:]
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        var resent = false
        while true {
            let left = Int(deadline.timeIntervalSinceNow * 1000)
            if left <= 0 { break }
            if !resent && left < timeoutMs / 2 {
                resent = true   // second pass for packets lost on busy Wi-Fi
                for ip in targets where found[ip] == nil { s.send(WizJSON.systemConfig, to: ip) }
            }
            guard let (text, from) = s.receive(timeoutMs: min(left, 300)) else { continue }
            guard let res = parseResult(text) else { continue }
            found[from] = FoundBulb(ip: from, mac: res["mac"] as? String ?? "")
        }
        return found.values.sorted { $0.ip < $1.ip }
    }

    static func discover(timeoutMs: Int = 2500) async -> [FoundBulb] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: discoverSync(timeoutMs: timeoutMs)) }
        }
    }

    /// All host addresses of the current Wi-Fi /24 (or smaller) network, excluding our own.
    static func subnetHosts() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        var best: (UInt32, UInt32)?
        while let p = ptr {
            let ifa = p.pointee
            ptr = ifa.ifa_next
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET),
                  let mask = ifa.ifa_netmask else { continue }
            let name = String(cString: ifa.ifa_name)
            if name.hasPrefix("lo") { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            if name == "en0" || best == nil { best = (ip, m) }
            if name == "en0" { break }
        }
        guard let (ip, rawMask) = best else { return result }
        let mask = rawMask < 0xFFFFFF00 ? UInt32(0xFFFFFF00) : rawMask   // never scan more than 254 hosts
        let net = ip & mask
        let count = ~mask
        if count < 2 { return result }
        for h in 1..<count {
            let a = net | h
            if a == ip { continue }
            result.append("\(a >> 24 & 255).\(a >> 16 & 255).\(a >> 8 & 255).\(a & 255)")
        }
        return result
    }

    static func isValidIP(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { p in p.count <= 3 && !p.isEmpty && p.allSatisfy(\.isNumber) && (Int(p) ?? 999) <= 255 }
    }
}
