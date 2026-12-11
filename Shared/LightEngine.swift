import Foundation

// MARK: - Colour helpers (no UIKit so the extension and tests can use them)

func rgbToHsv(_ r: Double, _ g: Double, _ b: Double) -> (h: Double, s: Double, v: Double) {
    let mx = max(r, g, b) / 255, mn = min(r, g, b) / 255, d = mx - mn
    var h = 0.0
    if d > 0 {
        let rr = r / 255, gg = g / 255, bb = b / 255
        if mx == rr { h = 60 * ((gg - bb) / d).truncatingRemainder(dividingBy: 6) }
        else if mx == gg { h = 60 * ((bb - rr) / d + 2) }
        else { h = 60 * ((rr - gg) / d + 4) }
        if h < 0 { h += 360 }
    }
    return (h, mx == 0 ? 0 : d / mx, mx)
}

func hsvToRgb(_ h: Double, _ s: Double, _ v: Double) -> (Double, Double, Double) {
    let c = v * s, hp = (h.truncatingRemainder(dividingBy: 360)) / 60
    let x = c * (1 - abs(hp.truncatingRemainder(dividingBy: 2) - 1)), m = v - c
    let (r, g, b): (Double, Double, Double)
    switch hp {
    case 0..<1: (r, g, b) = (c, x, 0)
    case 1..<2: (r, g, b) = (x, c, 0)
    case 2..<3: (r, g, b) = (0, c, x)
    case 3..<4: (r, g, b) = (0, x, c)
    case 4..<5: (r, g, b) = (x, 0, c)
    default: (r, g, b) = (c, 0, x)
    }
    return ((r + m) * 255, (g + m) * 255, (b + m) * 255)
}

/// One command for one bulb (index into the active bulb list).
struct LightCmd {
    let index: Int
    var r = 0, g = 0, b = 0, dim = 0
    var warmOK = false
    var raw: String? = nil      // e.g. OFF for strobe

    var rgb: Int { (r << 16) | (g << 8) | b }

    /// Final JSON for a bulb with its own brightness % and the warm-white option.
    func json(bulbBrightness: Int, warmWhite: Bool) -> String {
        if let raw = raw { return raw }
        let d = Int((Double(dim) * Double(bulbBrightness) / 100).rounded())
        var w = 0
        if warmOK && warmWhite {
            // Skin tones / fire: blend in the real warm-white LEDs, fully continuous (no flicker).
            let hsv = rgbToHsv(Double(r), Double(g), Double(b))
            let h = hsv.h
            let hueW: Double = h < 5 || h > 75 ? 0 : h < 20 ? (h - 5) / 15 : h <= 55 ? 1 : (75 - h) / 20
            let satW = max(0, min(1, (0.55 - hsv.s) / 0.55))
            w = Int((hueW * satW * 180).rounded())
        }
        return WizJSON.color(r, g, b, dim: d, w: w)
    }
}

// MARK: - Movie: screen colours + calm audio reaction

/// Audio-effect profiles: Smooth / Balanced / Punchy.
struct AudioProfile {
    let levelWeight: Double, boostWeight: Double, hitRatio: Double, hitGapMs: Double
    static func of(_ style: Int) -> AudioProfile {
        switch style {
        case 0: return AudioProfile(levelWeight: 0.18, boostWeight: 0.22, hitRatio: 2.8, hitGapMs: 1000)
        case 2: return AudioProfile(levelWeight: 0.32, boostWeight: 0.50, hitRatio: 1.9, hitGapMs: 400)
        default: return AudioProfile(levelWeight: 0.25, boostWeight: 0.35, hitRatio: 2.3, hitGapMs: 650)
        }
    }
}

final class MovieEngine {
    private let roles: [Int]
    private let zoneOf: [Int]
    private let dimFactor: [Double]
    private let boostFactor: [Double]
    private var cr: [Double], cg: [Double], cb: [Double], cd: [Double]
    private var tr = [Double](repeating: 255, count: 4), tg = [Double](repeating: 200, count: 4)
    private var tb = [Double](repeating: 150, count: 4), tv = [Double](repeating: 0.5, count: 4)
    private var lastSent: [[Int]]
    private var lastSendTime: [Double]
    private var darkSince = 0.0, snapUntil = 0.0, flashAt = 0.0, lastTick = 0.0
    private(set) var lastActivity = 0.0

    // audio state (fed from the audio callback; guarded by lock)
    private let lock = NSLock()
    private var env = 0.0, longAvg = 0.0, level = 0.0, prevVol = 0.0, lastHit = -1e9, frames = 0
    private var punchAt = 0.0, punchStrength = 0.0
    private var audioSeen = false

    init(roles: [Int], maxBrightness: Int) {
        self.roles = roles
        let n = roles.count
        let hasSides = roles.contains(Role.left.rawValue) || roles.contains(Role.right.rawValue)
        zoneOf = roles.map { r in
            switch r {
            case Role.left.rawValue: return 1
            case Role.right.rawValue: return 3
            case Role.front.rawValue: return hasSides ? 2 : 0
            default: return 0
            }
        }
        dimFactor = roles.map { r in
            switch r { case Role.back.rawValue: return 0.85; case Role.ceiling.rawValue: return 0.5
            case Role.left.rawValue, Role.right.rawValue: return 0.9; default: return 1 }
        }
        boostFactor = roles.map { r in r == Role.ceiling.rawValue ? 0.4 : r == Role.back.rawValue ? 1.2 : 1 }
        cr = Array(repeating: 255, count: n); cg = Array(repeating: 200, count: n); cb = Array(repeating: 150, count: n)
        cd = Array(repeating: Double(maxBrightness) * 0.5, count: n)
        lastSent = Array(repeating: [-1, -1, -1, -1], count: n)
        lastSendTime = Array(repeating: 0, count: n)
    }

    /// Feed one chunk's RMS loudness (0..1). Call from the audio thread.
    func audio(rms vol: Double, now: Double, style: Int) {
        lock.lock(); defer { lock.unlock() }
        audioSeen = true
        frames += 1
        env += (vol - env) * (vol > env ? 0.25 : 0.06)
        longAvg = frames < 20 ? env : longAvg + (env - longAvg) * 0.006
        let ref = max(longAvg, 0.004)
        let raw = env < 0.01 ? 0 : max(0, min(1, (env / ref - 1) / 1.6))
        level += (raw - level) * (raw > level ? 0.07 : 0.025)
        if level > 0.05 { lastActivity = now }
        let p = AudioProfile.of(style)
        if frames > 40 && vol > 0.03 && vol > ref * p.hitRatio && vol > prevVol * 1.25 && now - lastHit > p.hitGapMs {
            lastHit = now
            punchStrength = max(0.4, min(1, (vol / ref - p.hitRatio) / p.hitRatio + 0.4))
            punchAt = now
        }
        prevVol = vol
    }

    /// Feed a small RGB frame (w×h×3 bytes, display orientation).
    func frame(_ rgb: [UInt8], w: Int, h: Int, now: Double, ignoreSubtitles: Bool) {
        var top = -1, bottom = -1
        for y in 0..<h {
            var any = false
            for x in 0..<w {
                let o = (y * w + x) * 3
                if max(rgb[o], rgb[o + 1], rgb[o + 2]) >= 15 { any = true; break }
            }
            if any { if top < 0 { top = y }; bottom = y }
        }
        if top < 0 {
            if darkSince == 0 { darkSince = now }
            return
        }
        darkSince = 0
        var lastRow = bottom
        if ignoreSubtitles {
            let cut = Int(Double(bottom - top + 1) * 0.2)
            if bottom - cut > top { lastRow = bottom - cut }
        }
        var sr = [Double](repeating: 0, count: 4), sg = sr, sb = sr, sw = sr, sv = sr
        var cnt = [Int](repeating: 0, count: 4)
        let third = Double(w) / 3
        for y in top...lastRow {
            for x in 0..<w {
                let o = (y * w + x) * 3
                let pr = Int(rgb[o]), pg = Int(rgb[o + 1]), pb = Int(rgb[o + 2])
                let mx = max(pr, pg, pb)
                if mx < 15 { continue }
                let mn = min(pr, pg, pb)
                let weight = 1 + 2 * Double(mx - mn) / Double(mx)
                let zone = Double(x) < third ? 1 : Double(x) >= Double(w) - third ? 3 : 2
                for z in [0, zone] {
                    sr[z] += Double(pr) * weight; sg[z] += Double(pg) * weight; sb[z] += Double(pb) * weight
                    sw[z] += weight; sv[z] += Double(mx) / 255; cnt[z] += 1
                }
            }
        }
        guard sw[0] > 0 else { return }
        if sv[0] / Double(cnt[0]) > 0.08 { lastActivity = now }
        for z in 0..<4 {
            let src = sw[z] > 0 ? z : 0
            var hsv = rgbToHsv(sr[src] / sw[src], sg[src] / sw[src], sb[src] / sw[src])
            hsv.s = min(1, hsv.s * 1.3 + 0.04)
            let value = sv[src] / Double(max(cnt[src], 1))
            let (nr, ng, nb) = hsvToRgb(hsv.h, hsv.s, 1)
            if z == 0 {
                let jump = abs(nr - tr[0]) + abs(ng - tg[0]) + abs(nb - tb[0])
                let vJump = value - tv[0]
                if jump > 240 || abs(vJump) > 0.35 { snapUntil = now + 250 }
                if vJump > 0.35 { flashAt = now }
            }
            tr[z] = nr; tg[z] = ng; tb[z] = nb; tv[z] = value
        }
    }

    /// Advance the glide; returns commands for bulbs whose output changed. Call every ~50 ms.
    func step(now: Double, settings s: SyncSettings) -> [LightCmd] {
        let dt = lastTick == 0 ? 50 : max(1, min(1000, now - lastTick))
        lastTick = now
        let sceneDark = darkSince != 0 && now - darkSince > 400
        let interval = Double(s.smoothnessMs)
        let baseAlpha = now < snapUntil ? 0.6 : 0.3
        let a = 1 - pow(1 - baseAlpha, dt / interval)
        let maxB = Double(s.maxBrightness)

        lock.lock()
        let useSound = s.audioOn && audioSeen
        let soundLevel = level, pAt = punchAt, pStr = punchStrength
        lock.unlock()
        let prof = AudioProfile.of(s.audioStyle)
        let sinceHit = now - pAt
        let boost: Double = (!useSound || pAt == 0) ? 0 :
            sinceHit < 0 ? 0 : sinceHit < 120 ? pStr * sinceHit / 120 : pStr * exp(-(sinceHit - 120) / 550)
        let sinceFlash = now - flashAt
        let screenFlash = (flashAt == 0 || sinceFlash > 900) ? 0 : exp(-sinceFlash / 300)
        let upRate = maxB * 1.6 / 1000, downRate = maxB * 0.7 / 1000

        var out: [LightCmd] = []
        for i in 0..<roles.count {
            let z = zoneOf[i]
            cr[i] += (tr[z] - cr[i]) * a
            cg[i] += (tg[z] - cg[i]) * a
            cb[i] += (tb[z] - cb[i]) * a
            var target: Double
            if sceneDark {
                target = 10
            } else {
                let scene = 0.35 + 0.45 * tv[z]
                let sound = useSound ? prof.levelWeight * soundLevel : 0
                target = maxB * (scene + sound) * dimFactor[i]
            }
            target += maxB * (prof.boostWeight * boost * boostFactor[i] + 0.25 * screenFlash)
            target = max(10, min(maxB, target))
            let ad = 1 - pow(0.5, dt / interval)
            cd[i] += max(-downRate * dt, min(upRate * dt, (target - cd[i]) * ad))   // slew-limited: never jumps

            let oR = Int(cr[i].rounded()), oG = Int(cg[i].rounded()), oB = Int(cb[i].rounded())
            let oD = max(10, min(max(10, s.maxBrightness), Int(cd[i].rounded())))
            let ls = lastSent[i]
            let changed = abs(oR - ls[0]) + abs(oG - ls[1]) + abs(oB - ls[2]) > 6 || abs(oD - ls[3]) >= 2
            if changed || now - lastSendTime[i] > 1500 {
                out.append(LightCmd(index: i, r: oR, g: oG, b: oB, dim: oD, warmOK: true))
                lastSent[i] = [oR, oG, oB, oD]
                lastSendTime[i] = now
            }
        }
        return out
    }
}

// MARK: - Music: beats per band + BPM lock

final class Rolling {
    private var data: [Double]; private var idx = 0; private(set) var count = 0; private var sum = 0.0
    init(_ size: Int) { data = Array(repeating: 0, count: size) }
    func add(_ v: Double) {
        if count == data.count { sum -= data[idx] } else { count += 1 }
        data[idx] = v; sum += v; idx = (idx + 1) % data.count
    }
    func avg(_ fallback: Double) -> Double { count > 0 ? sum / Double(count) : fallback }
}

final class BeatAnalyzer {
    private let aBass: Double, aTreble: Double
    private var lpBass = 0.0, lpTreble = 0.0
    private let volHist = Rolling(30), bassHist = Rolling(43), midHist = Rolling(43), trebleHist = Rolling(43)
    private var lastVol = 0.0, lastBass = 0.0, lastMid = 0.0, lastTreble = 0.0
    private(set) var vol = 0.0, bass = 0.0, mid = 0.0, treble = 0.0, volAvg = 0.0, bassAvg = 0.0
    private(set) var volBeat = false, bassBeat = false, midBeat = false, trebleBeat = false

    init(sampleRate: Double) {
        aBass = 1 - exp(-2 * Double.pi * 150 / sampleRate)
        aTreble = 1 - exp(-2 * Double.pi * 4000 / sampleRate)
    }

    func process(_ x: UnsafeBufferPointer<Float>, now: Double, sens: Double, cooldown: Double) {
        var sAll = 0.0, sB = 0.0, sM = 0.0, sT = 0.0
        for v in x {
            let s = Double(v)
            lpBass += aBass * (s - lpBass)
            lpTreble += aTreble * (s - lpTreble)
            let m = lpTreble - lpBass, t = s - lpTreble
            sAll += s * s; sB += lpBass * lpBass; sM += m * m; sT += t * t
        }
        let n = Double(max(x.count, 1))
        vol = sqrt(sAll / n); bass = sqrt(sB / n); mid = sqrt(sM / n); treble = sqrt(sT / n)
        volAvg = volHist.avg(vol); bassAvg = bassHist.avg(bass)
        let midAvg = midHist.avg(mid), trebleAvg = trebleHist.avg(treble)
        volBeat = volHist.count >= 10 && vol > 0.012 && vol > volAvg * sens && now - lastVol >= cooldown
        if volBeat { lastVol = now }
        bassBeat = bassHist.count >= 10 && bass > 0.006 && bass > bassAvg * sens && now - lastBass >= cooldown
        if bassBeat { lastBass = now }
        midBeat = midHist.count >= 10 && mid > 0.006 && mid > midAvg * sens && now - lastMid >= cooldown
        if midBeat { lastMid = now }
        trebleBeat = trebleHist.count >= 10 && treble > 0.002 && treble > trebleAvg * sens * 1.1 && now - lastTreble >= cooldown
        if trebleBeat { lastTreble = now }
        volHist.add(vol); bassHist.add(bass); midHist.add(mid); trebleHist.add(treble)
    }

    func intensity(sens: Double, useBass: Bool) -> Double {
        let v = useBass ? bass : vol, a = useBass ? bassAvg : volAvg
        return max(0, min(1, (v / max(a, 1e-4) - sens) / sens))
    }
}

final class BpmTracker {
    private var onsets: [Double] = []
    private(set) var periodMs = 0.0
    private(set) var confident = false
    var bpm: Int { periodMs > 0 ? Int(60000 / periodMs) : 0 }

    func onBeat(_ t: Double) {
        onsets.append(t)
        if onsets.count > 16 { onsets.removeFirst() }
        guard onsets.count >= 6 else { confident = false; return }
        var iv: [Double] = []
        for i in 1..<onsets.count {
            var d = onsets[i] - onsets[i - 1]
            while d > 1000 { d /= 2 }
            if d >= 300 && d <= 1000 { iv.append(d) }
        }
        guard iv.count >= 5 else { confident = false; return }
        let med = iv.sorted()[iv.count / 2]
        let good = iv.filter { abs($0 - med) < med * 0.12 }.count
        periodMs = med
        confident = Double(good) / Double(iv.count) >= 0.6
    }
}

final class MusicEngine {
    private let roles: [Int]
    private let analyzer: BeatAnalyzer
    private let bpm = BpmTracker()
    private var colors: [Int], level: [Double], floor: [Double], lastSentDim: [Int]
    private var lastPrimary = 0.0, predicted = 0, beatCount = 0, lastColorIdx = -1, lastFrame = 0.0
    var currentBPM: Int? { bpm.confident ? bpm.bpm : nil }

    init(roles: [Int], sampleRate: Double, maxBrightness: Int) {
        self.roles = roles
        analyzer = BeatAnalyzer(sampleRate: sampleRate)
        let n = roles.count
        colors = Array(repeating: 0xFFFFFF, count: n)
        level = Array(repeating: Double(maxBrightness) * 0.35, count: n)
        floor = Array(repeating: 0.35, count: n)
        lastSentDim = Array(repeating: -1, count: n)
    }

    private func nextColor(_ s: SyncSettings) -> Int {
        let pal = palettes[max(0, min(2, s.palette))]
        var i = Int.random(in: 0..<pal.count)
        if i == lastColorIdx { i = (i + 1) % pal.count }
        lastColorIdx = i
        return pal[i]
    }

    private func cmd(_ i: Int, _ s: SyncSettings) -> LightCmd {
        let c = colors[i]
        let d = max(10, min(max(10, s.maxBrightness), Int(level[i].rounded())))
        lastSentDim[i] = d
        return LightCmd(index: i, r: c >> 16 & 255, g: c >> 8 & 255, b: c & 255, dim: d)
    }

    /// Process ~1024 samples. Returns light commands.
    func process(_ x: UnsafeBufferPointer<Float>, now: Double, settings s: SyncSettings) -> [LightCmd] {
        let dt = lastFrame == 0 ? 23 : max(1, min(200, now - lastFrame))
        lastFrame = now
        let n = roles.count
        let cooldown = Double(s.smoothnessMs)
        analyzer.process(x, now: now, sens: s.sensitivity, cooldown: cooldown)
        var out: [LightCmd] = []
        let maxB = Double(s.maxBrightness)
        func flash(_ i: Int, _ c: Int, _ intensity: Double) {
            colors[i] = c
            level[i] = maxB * (0.65 + 0.35 * intensity)
            floor[i] = 0.35
            out.append(cmd(i, s))
        }
        func group(_ rs: [Int]) -> [Int] {
            let g = (0..<n).filter { rs.contains(roles[$0]) }
            return g.isEmpty ? Array(0..<n) : g
        }
        let style = n == 1 ? 0 : s.musicStyle
        if style == 3 {
            if analyzer.bassBeat {
                bpm.onBeat(now)
                let c = nextColor(s)
                for i in group([Role.back.rawValue, Role.ceiling.rawValue]) { flash(i, c, analyzer.intensity(sens: s.sensitivity, useBass: true)) }
            }
            if analyzer.midBeat { let c = nextColor(s); for i in group([Role.front.rawValue]) { flash(i, c, 0.6) } }
            if analyzer.trebleBeat { let c = nextColor(s); for i in group([Role.left.rawValue, Role.right.rawValue]) { flash(i, c, 0.5) } }
        } else {
            var trigger = s.beatBass ? (analyzer.bassBeat || (analyzer.bass < 0.003 && analyzer.volBeat)) : analyzer.volBeat
            var intensity = analyzer.intensity(sens: s.sensitivity, useBass: s.beatBass)
            if trigger {
                bpm.onBeat(now); predicted = 0
            } else if s.bpmLock && bpm.confident && predicted < 4 && analyzer.vol > 0.008 &&
                        now - lastPrimary >= bpm.periodMs + 60 && now - lastPrimary >= cooldown {
                trigger = true; predicted += 1; intensity = 0.3
            }
            if trigger {
                lastPrimary = now
                beatCount += 1
                switch style {
                case 1:
                    let pal = palettes[max(0, min(2, s.palette))]
                    let start = Int.random(in: 0..<pal.count)
                    for i in 0..<n { flash(i, pal[(start + i * 3) % pal.count], intensity) }
                case 2:
                    let pos = beatCount % n
                    flash(pos, nextColor(s), intensity)
                    for i in 0..<n where i != pos { floor[i] = 0.2 }
                default:
                    let c = nextColor(s)
                    for i in 0..<n { flash(i, c, intensity) }
                }
            }
        }
        // Smooth fall after each beat.
        let k = 1 - exp(-dt / max(cooldown * 2.5, 350))
        for i in 0..<n {
            level[i] += (maxB * floor[i] - level[i]) * k
            let d = max(10, min(max(10, s.maxBrightness), Int(level[i].rounded())))
            if abs(d - lastSentDim[i]) >= 3 && !out.contains(where: { $0.index == i }) { out.append(cmd(i, s)) }
        }
        return out
    }
}

// MARK: - Party effects

final class EffectEngine {
    private let n: Int
    private let start: Double
    private var lastDisco = 0.0
    private var strobeOn = false
    private var lastStrobeSend = -1

    init(count: Int, now: Double) { n = count; start = now }

    func step(now: Double, settings s: SyncSettings) -> [LightCmd] {
        let speed = max(1, min(10, s.effectSpeed))
        let sf = 0.2 + Double(speed - 1) * 0.2
        let t = (now - start) / 1000
        let maxB = s.maxBrightness
        let pal = palettes[max(0, min(2, s.palette))]
        var out: [LightCmd] = []
        func c(_ i: Int, _ rgb: Int, _ d: Int) -> LightCmd { LightCmd(index: i, r: rgb >> 16 & 255, g: rgb >> 8 & 255, b: rgb & 255, dim: d) }
        switch s.effect {
        case 1: // police
            let phase = Int(t * 3 * sf) % 2
            for i in 0..<n { out.append(c(i, (i + phase) % 2 == 0 ? 0xFF0000 : 0x0028FF, maxB)) }
        case 2: // strobe
            let period = Double(max(120, 700 - speed * 55))
            let on = Int((now - start) / period) % 2 == 0
            if on != strobeOn || lastStrobeSend < 0 {
                strobeOn = on; lastStrobeSend = 1
                for i in 0..<n {
                    var cmd = c(i, 0xFFFFFF, maxB)
                    if !on { cmd.raw = WizJSON.off; cmd.r = 0; cmd.g = 0; cmd.b = 0; cmd.dim = 0 }
                    out.append(cmd)
                }
            }
        case 3: // breathing
            let sN = 0.5 + 0.5 * sin(t * sf * Double.pi / 2)
            let col = pal[Int(t * sf / 4) % pal.count]
            let d = Int(10 + Double(maxB - 10) * sN)
            for i in 0..<n { out.append(c(i, col, d)) }
        case 4: // disco
            let period = Double(max(150, 900 - speed * 70))
            if now - lastDisco >= period {
                lastDisco = now
                for i in 0..<n { out.append(c(i, pal[Int.random(in: 0..<pal.count)], maxB)) }
            }
        default: // rainbow wave
            for i in 0..<n {
                let (r, g, b) = hsvToRgb((t * 60 * sf + Double(i) * 360 / Double(n)).truncatingRemainder(dividingBy: 360), 1, 1)
                out.append(LightCmd(index: i, r: Int(r), g: Int(g), b: Int(b), dim: maxB))
            }
        }
        return out
    }
}
