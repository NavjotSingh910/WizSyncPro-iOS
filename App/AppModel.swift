import SwiftUI
import UIKit
import AVFoundation
import ReplayKit

/// Thread-safe copy of the settings for audio/timer threads.
final class SettingsBox {
    private let lock = NSLock()
    private var _value: SyncSettings
    init(_ v: SyncSettings) { _value = v }
    var value: SyncSettings {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

/// Sends commands to bulbs (with per-bulb brightness, warm white and optional light delay).
final class LinkSet {
    let links: [BulbLink]
    private let brightness: [Int]
    private let box: SettingsBox
    init(bulbs: [Bulb], box: SettingsBox) {
        links = bulbs.map { BulbLink(bulb: $0) }
        brightness = bulbs.map(\.brightness)
        self.box = box
    }
    func deliver(_ cmds: [LightCmd], delayed: Bool) {
        let s = box.value
        let send = {
            for c in cmds where c.index < self.links.count {
                self.links[c.index].send(c.json(bulbBrightness: self.brightness[c.index], warmWhite: s.warmWhite))
            }
        }
        if delayed && s.delayMs > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(s.delayMs), execute: send)
        } else {
            send()
        }
    }
    func close() { links.forEach { $0.close() } }
}

/// Music mode: listens through the microphone (keeps running in the background).
final class MusicRunner {
    private let engine = AVAudioEngine()
    private let links: LinkSet
    private let box: SettingsBox
    private let onColor: (Int, String?) -> Void

    init(links: LinkSet, box: SettingsBox, onColor: @escaping (Int, String?) -> Void) {
        self.links = links; self.box = box; self.onColor = onColor
    }

    func start(roles: [Int]) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth])
        try session.setActive(true)
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        let brain = MusicEngine(roles: roles, sampleRate: fmt.sampleRate, maxBrightness: box.value.maxBrightness)
        let sr = fmt.sampleRate
        var lastUI = 0.0
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buffer, _ in
            guard let self = self, let ch = buffer.floatChannelData?[0] else { return }
            let n = Int(buffer.frameLength)
            let end = ProcessInfo.processInfo.systemUptime * 1000
            var off = 0
            while off < n {
                let len = min(1024, n - off)
                let now = end - Double(n - off) / sr * 1000
                let cmds = brain.process(UnsafeBufferPointer(start: ch + off, count: len), now: now, settings: self.box.value)
                if !cmds.isEmpty {
                    self.links.deliver(cmds, delayed: true)
                    if now - lastUI > 100, let c = cmds.first {
                        lastUI = now
                        self.onColor(c.rgb, brain.currentBPM.map { "♪ \($0) BPM" })
                    }
                }
                off += len
            }
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Party effects (run while the app is open).
final class EffectRunner {
    private var timer: DispatchSourceTimer?
    private let links: LinkSet
    private let box: SettingsBox
    private let onColor: (Int) -> Void
    init(links: LinkSet, box: SettingsBox, onColor: @escaping (Int) -> Void) {
        self.links = links; self.box = box; self.onColor = onColor
    }
    func start(count: Int) {
        let fx = EffectEngine(count: count, now: ProcessInfo.processInfo.systemUptime * 1000)
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "wiz.effects"))
        t.schedule(deadline: .now(), repeating: .milliseconds(Int(BulbLink.minInterval * 1000)))
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            let cmds = fx.step(now: ProcessInfo.processInfo.systemUptime * 1000, settings: self.box.value)
            if !cmds.isEmpty {
                self.links.deliver(cmds, delayed: false)
                if let c = cmds.first { self.onColor(c.rgb) }
            }
        }
        t.resume()
        timer = t
    }
    func stop() { timer?.cancel(); timer = nil }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var bulbs: [Bulb] { didSet { Store.save(bulbs) } }
    @Published var settings: SyncSettings {
        didSet { Store.save(settings); box.value = settings }
    }
    @Published var appRunning = false          // music / party
    @Published var movieRunning = false        // screen broadcast extension
    @Published var status = "Ready"
    @Published var preview = Color(white: 0.22)
    @Published var scanning = false
    @Published var online: [String: Bool] = [:]
    @Published var sleepUntil: Double = Store.sleepUntil

    var running: Bool { appRunning || movieRunning }
    var activeBulbs: [Bulb] { Store.activeBulbs(bulbs) }

    let picker: RPSystemBroadcastPickerView = {
        let p = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        p.showsMicrophoneButton = false
        if let id = Bundle.main.bundleIdentifier { p.preferredExtension = id + ".broadcast" }
        return p
    }()

    private let box: SettingsBox
    private var linkSet: LinkSet?
    private var music: MusicRunner?
    private var effects: EffectRunner?
    private var previous: [String: [String: Any]] = [:]
    private var poll: Timer?

    init() {
        let s = Store.loadSettings()
        settings = s
        bulbs = Store.loadBulbs()
        box = SettingsBox(s)
        poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        let was = movieRunning
        movieRunning = Store.broadcastRunning
        if movieRunning {
            let c = Store.broadcastColor
            preview = Color(red: Double(c >> 16 & 255) / 255, green: Double(c >> 8 & 255) / 255, blue: Double(c & 255) / 255)
            status = settings.audioOn ? "Movie sync · screen + audio" : "Movie sync · screen only"
        } else if was {
            status = "Ready"
            preview = Color(white: 0.22)
        }
        // Sleep timer for music / party (the movie extension checks it itself).
        if appRunning, sleepUntil > 0, Date().timeIntervalSince1970 >= sleepUntil {
            let json = settings.sleepAction == 2 ? WizJSON.off : WizJSON.normalWhite
            stop(skipAfter: true)
            clearSleep()
            let ips = activeBulbs.map(\.ip)
            Task { try? await Task.sleep(nanoseconds: 300_000_000); _ = await WizClient.sendToAll(ips, json) }
        }
        if sleepUntil > 0 && !running && sleepUntil != -1 && Date().timeIntervalSince1970 > sleepUntil { clearSleep() }
    }

    // MARK: start / stop

    func startTapped() {
        guard !activeBulbs.isEmpty else { status = "Add a bulb first (Bulbs tab)"; return }
        switch settings.mode {
        case .movie:
            // Opens iOS Screen Recording sheet with our extension selected → "Start Broadcast".
            for case let button as UIButton in picker.subviews { button.sendActions(for: .allTouchEvents) }
        case .music:
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                Task { @MainActor in
                    if granted { await self.startInApp() } else { self.status = "Allow the microphone in Settings → WiZ Sync Pro" }
                }
            }
        case .party:
            Task { await startInApp() }
        }
    }

    private func startInApp() async {
        stop(skipAfter: true)
        let bulbs = activeBulbs
        previous = [:]
        for b in bulbs { previous[b.id] = await WizClient.getPilot(b.ip) }
        let set = LinkSet(bulbs: bulbs, box: box)
        linkSet = set
        let onColor: (Int) -> Void = { [weak self] c in
            DispatchQueue.main.async {
                self?.preview = Color(red: Double(c >> 16 & 255) / 255, green: Double(c >> 8 & 255) / 255, blue: Double(c & 255) / 255)
            }
        }
        if settings.mode == .music {
            let runner = MusicRunner(links: set, box: box) { [weak self] c, bpm in
                onColor(c)
                DispatchQueue.main.async { self?.status = "Music · listening" + (bpm.map { " · \($0)" } ?? "") }
            }
            do {
                try runner.start(roles: bulbs.map(\.role))
                music = runner
                status = "Music · listening"
            } catch {
                status = "Microphone error: \(error.localizedDescription)"
                set.close(); linkSet = nil
                return
            }
        } else {
            let runner = EffectRunner(links: set, box: box, onColor: onColor)
            runner.start(count: bulbs.count)
            effects = runner
            status = "Party · keep the app open"
        }
        appRunning = true
        UIApplication.shared.isIdleTimerDisabled = settings.mode == .party
    }

    func stop(skipAfter: Bool = false) {
        if movieRunning {
            Store.defaults.set(Date().timeIntervalSince1970, forKey: "bc_stop_request")
            status = "Stopping…"
        }
        guard appRunning else { return }
        music?.stop(); music = nil
        effects?.stop(); effects = nil
        linkSet?.close(); linkSet = nil
        appRunning = false
        UIApplication.shared.isIdleTimerDisabled = false
        status = "Ready"
        preview = Color(white: 0.22)
        if !skipAfter {
            let action = settings.afterStop
            let prev = previous
            let targets = activeBulbs
            Task {
                try? await Task.sleep(nanoseconds: 250_000_000)
                for b in targets {
                    let json = action == 1 ? WizJSON.normalWhite : action == 2 ? WizJSON.off : WizJSON.restore(prev[b.id])
                    _ = await WizClient.request(b.ip, json, timeoutMs: 600)
                }
            }
        }
    }

    // MARK: quick actions

    func normalWhite() {
        stop(skipAfter: true)
        let ips = (activeBulbs.isEmpty ? bulbs : activeBulbs).map(\.ip)
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            let ok = await WizClient.sendToAll(ips, WizJSON.normalWhite)
            status = ok > 0 ? "Normal white" : "No reply from bulbs"
        }
    }

    func applyScene(_ id: Int, _ name: String) {
        stop(skipAfter: true)
        let ips = (activeBulbs.isEmpty ? bulbs : activeBulbs).map(\.ip)
        let json = WizJSON.scene(id, speed: settings.sceneSpeed, dim: settings.maxBrightness)
        Task { let ok = await WizClient.sendToAll(ips, json); status = ok > 0 ? "\(name) on" : "No reply from bulbs" }
    }

    func applyColor(_ color: Color) {
        stop(skipAfter: true)
        let ui = UIColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        let ips = (activeBulbs.isEmpty ? bulbs : activeBulbs).map(\.ip)
        let json = WizJSON.color(Int(r * 255), Int(g * 255), Int(b * 255), dim: settings.maxBrightness)
        Task { _ = await WizClient.sendToAll(ips, json) }
    }

    func applyWhite(kelvin: Int) {
        stop(skipAfter: true)
        let ips = (activeBulbs.isEmpty ? bulbs : activeBulbs).map(\.ip)
        Task { _ = await WizClient.sendToAll(ips, WizJSON.temp(kelvin, dim: settings.maxBrightness)) }
    }

    func setSleep(minutes: Int) {
        let v: Double = minutes == 0 ? 0 : minutes < 0 ? -1 : Date().timeIntervalSince1970 + Double(minutes) * 60
        sleepUntil = v
        Store.sleepUntil = v
    }

    private func clearSleep() { sleepUntil = 0; Store.sleepUntil = 0 }

    var sleepLabel: String {
        if sleepUntil == -1 { return "Movie end" }
        if sleepUntil > 0 {
            let left = Int((sleepUntil - Date().timeIntervalSince1970) / 60) + 1
            return left > 0 ? "\(left) min" : "Off"
        }
        return "Off"
    }

    // MARK: bulbs

    func scan() {
        scanning = true
        Task {
            let found = await WizClient.discover(timeoutMs: 2500)
            var list = bulbs
            let added = Store.merge(found, into: &list)
            bulbs = list
            scanning = false
            status = found.isEmpty ? "No bulbs found — same Wi-Fi? Allow Local Network in Settings."
                                   : "Found \(found.count) bulb(s), \(added) new"
            await checkOnline()
        }
    }

    func addBulb(ip: String) {
        let ip = ip.trimmingCharacters(in: .whitespaces)
        guard WizClient.isValidIP(ip) else { status = "Not a valid IP"; return }
        guard !bulbs.contains(where: { $0.ip == ip }) else { status = "Already added"; return }
        Task {
            let mac = await WizClient.getMac(ip) ?? ""
            var list = bulbs
            _ = Store.merge([FoundBulb(ip: ip, mac: mac)], into: &list)
            bulbs = list
            status = mac.isEmpty ? "Added \(ip) — no reply yet, check the IP" : "Added \(ip)"
            await checkOnline()
        }
    }

    func checkOnline() async {
        for b in bulbs { online[b.id] = await WizClient.getPilot(b.ip) != nil }
        // A silent bulb may have a new IP: find it again by MAC.
        let missing = bulbs.filter { online[$0.id] == false && !$0.mac.isEmpty }
        if !missing.isEmpty {
            let found = await WizClient.discover(timeoutMs: 2000)
            var list = bulbs
            for f in found { if let i = list.firstIndex(where: { $0.mac == f.mac && $0.ip != f.ip }) { list[i].ip = f.ip; online[list[i].id] = true } }
            bulbs = list
        }
    }

    func identify(_ b: Bulb) { Task { await WizClient.identify(b.ip) } }

    func update(_ b: Bulb, _ change: (inout Bulb) -> Void) {
        guard let i = bulbs.firstIndex(where: { $0.id == b.id }) else { return }
        var copy = bulbs[i]; change(&copy); bulbs[i] = copy
    }

    func remove(_ b: Bulb) { bulbs.removeAll { $0.id == b.id } }

    func resetAdvanced() {
        let d = SyncSettings()
        settings.smoothnessMs = d.smoothnessMs; settings.sensitivity = d.sensitivity; settings.delayMs = d.delayMs
        settings.beatBass = d.beatBass; settings.bpmLock = d.bpmLock; settings.subtitleIgnore = d.subtitleIgnore
        settings.warmWhite = d.warmWhite
    }

    // MARK: presets

    struct Preset { let name: String; let mode: SyncMode; let bri: Int; let smooth: Int; let audio: Int; let sens: Double; let palette: Int }
    let presets: [Preset] = [
        Preset(name: "Action", mode: .movie, bri: 85, smooth: 150, audio: 1, sens: 1.3, palette: 0),
        Preset(name: "Drama", mode: .movie, bri: 65, smooth: 280, audio: 0, sens: 1.7, palette: 0),
        Preset(name: "Gaming", mode: .movie, bri: 85, smooth: 100, audio: 2, sens: 1.4, palette: 0),
        Preset(name: "Party", mode: .music, bri: 90, smooth: 160, audio: 1, sens: 1.35, palette: 0),
        Preset(name: "Chill", mode: .music, bri: 60, smooth: 260, audio: 0, sens: 1.6, palette: 1)
    ]

    func apply(_ p: Preset) {
        var s = settings
        s.maxBrightness = p.bri; s.smoothnessMs = p.smooth; s.audioStyle = p.audio; s.sensitivity = p.sens
        if p.mode == .music { s.palette = p.palette; s.musicStyle = p.name == "Party" ? 1 : 0 }
        settings = s
        status = "\(p.name) applied"
    }
}
