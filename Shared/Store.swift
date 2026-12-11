import Foundation

enum Role: Int, CaseIterable, Codable {
    case front = 0, back, left, right, ceiling, off
    var name: String { ["Front", "Back", "Left", "Right", "Ceiling", "Off"][rawValue] }
    var help: String {
        ["Behind the screen", "Behind you", "Left wall", "Right wall", "Ceiling", "Not used"][rawValue]
    }
    /// Order around the room for chase / rainbow.
    var order: Int { [0, 2, 3, 1, 4, 5][rawValue] }
}

struct Bulb: Codable, Identifiable, Equatable {
    var mac: String
    var ip: String
    var name: String
    var role: Int
    var brightness: Int = 100
    var id: String { mac.isEmpty ? ip : mac }
}

enum SyncMode: Int, Codable, CaseIterable {
    case movie = 0, music, party
    var title: String { ["Movie", "Music", "Party"][rawValue] }
    var icon: String { ["film", "music.note", "sparkles"][rawValue] }
}

/// Everything the user can set. Shared with the screen-broadcast extension.
struct SyncSettings: Codable, Equatable {
    var mode: SyncMode = .movie
    var maxBrightness: Int = 80          // 20..100
    var audioOn: Bool = true
    var audioStyle: Int = 0              // 0 smooth, 1 balanced, 2 punchy
    var smoothnessMs: Int = 150          // 100..350
    var subtitleIgnore: Bool = true
    var warmWhite: Bool = true
    var sensitivity: Double = 1.45       // music
    var palette: Int = 0                 // 0 neon, 1 chill, 2 sunset
    var musicStyle: Int = 0              // 0 all same, 1 each different, 2 chase, 3 bass split
    var beatBass: Bool = true
    var bpmLock: Bool = true
    var delayMs: Int = 0
    var effect: Int = 0                  // 0 rainbow, 1 police, 2 strobe, 3 breathing, 4 disco
    var effectSpeed: Int = 5
    var sceneSpeed: Int = 100
    var afterStop: Int = 0               // 0 restore previous, 1 normal white, 2 off
    var sleepAction: Int = 1             // 1 normal white, 2 off
    var strobeAccepted: Bool = false
    var proMode: Bool = false
}

/// Settings + bulbs in an App Group so the broadcast extension can read them.
/// Falls back to the app's own storage if the group isn't available (some sideload setups).
enum Store {
    static let groupID = "group.com.wizsync.pro"
    static let defaults: UserDefaults = UserDefaults(suiteName: groupID) ?? .standard

    static func loadSettings() -> SyncSettings {
        guard let d = defaults.data(forKey: "settings"),
              let s = try? JSONDecoder().decode(SyncSettings.self, from: d) else { return SyncSettings() }
        return s
    }

    static func save(_ s: SyncSettings) {
        if let d = try? JSONEncoder().encode(s) { defaults.set(d, forKey: "settings") }
    }

    static func loadBulbs() -> [Bulb] {
        guard let d = defaults.data(forKey: "bulbs"),
              let b = try? JSONDecoder().decode([Bulb].self, from: d) else { return [] }
        return b
    }

    static func save(_ bulbs: [Bulb]) {
        if let d = try? JSONEncoder().encode(bulbs) { defaults.set(d, forKey: "bulbs") }
    }

    static func activeBulbs(_ bulbs: [Bulb]) -> [Bulb] {
        bulbs.filter { $0.role != Role.off.rawValue }
            .sorted { (Role(rawValue: $0.role)?.order ?? 9) < (Role(rawValue: $1.role)?.order ?? 9) }
    }

    /// Merge scan results into the list. Returns the number of new bulbs.
    static func merge(_ found: [FoundBulb], into bulbs: inout [Bulb]) -> Int {
        var added = 0
        for f in found {
            if !f.mac.isEmpty, let i = bulbs.firstIndex(where: { $0.mac == f.mac }) { bulbs[i].ip = f.ip; continue }
            if let i = bulbs.firstIndex(where: { $0.ip == f.ip }) {
                if bulbs[i].mac.isEmpty { bulbs[i].mac = f.mac }
                continue
            }
            let used = Set(bulbs.map(\.role))
            let role = [0, 1, 2, 3, 4].first { !used.contains($0) } ?? Role.off.rawValue
            bulbs.append(Bulb(mac: f.mac, ip: f.ip, name: "Bulb \(bulbs.count + 1)", role: role))
            added += 1
        }
        return added
    }

    // Live status written by the broadcast extension (so the app can show "running").
    static func setBroadcastHeartbeat() { defaults.set(Date().timeIntervalSince1970, forKey: "bc_heartbeat") }
    static func clearBroadcastHeartbeat() { defaults.removeObject(forKey: "bc_heartbeat") }
    static var broadcastRunning: Bool {
        let t = defaults.double(forKey: "bc_heartbeat")
        return t > 0 && Date().timeIntervalSince1970 - t < 3
    }
    static func setBroadcastColor(_ rgb: Int) { defaults.set(rgb, forKey: "bc_color") }
    static var broadcastColor: Int { defaults.integer(forKey: "bc_color") }

    /// Sleep timer end (epoch seconds, 0 = off; -1 = end of movie).
    static var sleepUntil: Double {
        get { defaults.double(forKey: "sleep_until") }
        set { defaults.set(newValue, forKey: "sleep_until") }
    }
}

let palettes: [[Int]] = [
    [0xFF00FF, 0x00FFFF, 0x39FF14, 0xFF1493, 0x0040FF, 0xFFFF00, 0xFF5F00, 0x9D00FF],
    [0x0000FF, 0x4B0082, 0x6A0DAD, 0x1E90FF, 0x00BFFF, 0x8A2BE2, 0x7B68EE, 0x00CED1],
    [0xFF4500, 0xFF8C00, 0xFF2400, 0xFF6F61, 0xFFA500, 0xE25822, 0xFF0040, 0xFFB000]
]
