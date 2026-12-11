import ReplayKit
import CoreMedia
import CoreVideo
import ImageIO
import AVFoundation

/// Runs while iOS Screen Recording ("Broadcast") is on: reads the screen + app audio
/// and drives the WiZ bulbs directly over local UDP.
class SampleHandler: RPBroadcastSampleHandler {
    private var links: [BulbLink] = []
    private var bulbs: [Bulb] = []
    private var previous: [String: [String: Any]] = [:]
    private var engine: MovieEngine?
    private var settings = SyncSettings()
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "wiz.movie")

    private let frameLock = NSLock()
    private var latestFrame: (rgb: [UInt8], w: Int, h: Int)?
    private var lastFrameAt = 0.0
    private var lastHousekeeping = 0.0
    private var startedAt = Date().timeIntervalSince1970
    private var finished = false

    private func now() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        settings = Store.loadSettings()
        startedAt = Date().timeIntervalSince1970
        var list = Store.activeBulbs(Store.loadBulbs())
        if list.isEmpty {
            // Settings not shared (or no bulbs saved): find bulbs ourselves.
            list = WizClient.discoverSync(timeoutMs: 2000).enumerated().map {
                Bulb(mac: $0.element.mac, ip: $0.element.ip, name: "Bulb \($0.offset + 1)", role: Role.front.rawValue)
            }
        }
        guard !list.isEmpty else {
            fail("No WiZ bulbs found. Open WiZ Sync Pro → Bulbs → Find bulbs, then try again.")
            return
        }
        bulbs = list
        for b in list { previous[b.id] = WizClient.getPilotSync(b.ip) }
        links = list.map { BulbLink(bulb: $0) }
        engine = MovieEngine(roles: list.map(\.role), maxBrightness: settings.maxBrightness)
        Store.defaults.removeObject(forKey: "bc_stop_request")
        Store.setBroadcastHeartbeat()

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        guard let engine = engine, !finished else { return }
        let t = now()
        frameLock.lock()
        let f = latestFrame
        latestFrame = nil
        frameLock.unlock()
        if let f = f { engine.frame(f.rgb, w: f.w, h: f.h, now: t, ignoreSubtitles: settings.subtitleIgnore) }

        let cmds = engine.step(now: t, settings: settings)
        for c in cmds where c.index < links.count {
            links[c.index].send(c.json(bulbBrightness: bulbs[c.index].brightness, warmWhite: settings.warmWhite))
            if c.index == 0 { Store.setBroadcastColor(c.rgb) }
        }

        if t - lastHousekeeping > 1000 {
            lastHousekeeping = t
            settings = Store.loadSettings()          // live changes from the app (audio on/off, brightness…)
            Store.setBroadcastHeartbeat()
            for l in links where l.needsKeepalive { l.send(WizJSON.getPilot) }
            let stopReq = Store.defaults.double(forKey: "bc_stop_request")
            if stopReq > startedAt { shutdown(finalJSON: nil); fail("Stopped from WiZ Sync Pro"); return }
            let sleep = Store.sleepUntil
            let movieEnded = sleep == -1 && engine.lastActivity > 0 && t - engine.lastActivity > 180_000
            if (sleep > 0 && Date().timeIntervalSince1970 >= sleep) || movieEnded {
                Store.sleepUntil = 0
                let json = settings.sleepAction == 2 ? WizJSON.off : WizJSON.normalWhite
                shutdown(finalJSON: json)
                fail("Sleep timer ended")
            }
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard !finished else { return }
        switch sampleBufferType {
        case .video:
            let t = now()
            guard t - lastFrameAt >= 45, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            lastFrameAt = t
            var orientation = CGImagePropertyOrientation.up
            if let n = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
               let o = CGImagePropertyOrientation(rawValue: n.uint32Value) {
                orientation = o
            }
            if let f = downsample(pb, orientation: orientation) {
                frameLock.lock(); latestFrame = f; frameLock.unlock()
            }
        case .audioApp:
            if settings.audioOn, let rms = rmsOf(sampleBuffer) {
                engine?.audio(rms: rms, now: now(), style: settings.audioStyle)
            }
        default:
            break
        }
    }

    override func broadcastPaused() {}
    override func broadcastResumed() {}

    override func broadcastFinished() {
        shutdown(finalJSON: nil)
    }

    // MARK: helpers

    private func fail(_ message: String) {
        finished = true
        finishBroadcastWithError(NSError(domain: "WizSyncPro", code: 1, userInfo: [NSLocalizedDescriptionKey: message]))
    }

    /// Stops the sync and runs the "when sync stops" action (or [finalJSON] for the sleep timer).
    private func shutdown(finalJSON: String?) {
        guard timer != nil else { return }
        timer?.cancel()
        timer = nil
        finished = true
        links.forEach { $0.close() }
        Store.clearBroadcastHeartbeat()
        let action = settings.afterStop
        Thread.sleep(forTimeInterval: 0.2)
        for b in bulbs {
            let json = finalJSON ?? (action == 1 ? WizJSON.normalWhite : action == 2 ? WizJSON.off : WizJSON.restore(previous[b.id]))
            _ = WizClient.requestSync(b.ip, json, timeoutMs: 500)
        }
    }

    /// Samples the screen into a tiny 32×18 (or 18×32) RGB grid in display orientation.
    private func downsample(_ pb: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> (rgb: [UInt8], w: Int, h: Int)? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let bw = CVPixelBufferGetWidth(pb), bh = CVPixelBufferGetHeight(pb)
        let rotatedSet: [CGImagePropertyOrientation] = [.left, .right, .leftMirrored, .rightMirrored]
        let rotated = rotatedSet.contains(orientation)
        let dispW = rotated ? bh : bw, dispH = rotated ? bw : bh
        let (W, H) = dispW >= dispH ? (32, 18) : (18, 32)
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        var out = [UInt8](repeating: 0, count: W * H * 3)

        let biplanar = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let fullRange = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        if !biplanar && fmt != kCVPixelFormatType_32BGRA { return nil }

        for oy in 0..<H {
            for ox in 0..<W {
                let u = (Double(ox) + 0.5) / Double(W), v = (Double(oy) + 0.5) / Double(H)
                var bu = u, bv = v
                switch orientation {
                case .right, .rightMirrored: bu = v; bv = 1 - u
                case .left, .leftMirrored: bu = 1 - v; bv = u
                case .down, .downMirrored: bu = 1 - u; bv = 1 - v
                default: break
                }
                let bx = min(bw - 1, max(0, Int(bu * Double(bw))))
                let by = min(bh - 1, max(0, Int(bv * Double(bh))))
                var r = 0.0, g = 0.0, b = 0.0
                if biplanar {
                    guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
                          let cBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else { return nil }
                    let yRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
                    var yv = Double(yBase.load(fromByteOffset: by * yRow + bx, as: UInt8.self))
                    let cOff = (by / 2) * cRow + (bx / 2) * 2
                    var cb = Double(cBase.load(fromByteOffset: cOff, as: UInt8.self)) - 128
                    var cr = Double(cBase.load(fromByteOffset: cOff + 1, as: UInt8.self)) - 128
                    if !fullRange { yv = (yv - 16) * 255 / 219; cb *= 255.0 / 224; cr *= 255.0 / 224 }
                    r = yv + 1.402 * cr
                    g = yv - 0.344136 * cb - 0.714136 * cr
                    b = yv + 1.772 * cb
                } else {
                    guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
                    let row = CVPixelBufferGetBytesPerRow(pb)
                    let off = by * row + bx * 4
                    b = Double(base.load(fromByteOffset: off, as: UInt8.self))
                    g = Double(base.load(fromByteOffset: off + 1, as: UInt8.self))
                    r = Double(base.load(fromByteOffset: off + 2, as: UInt8.self))
                }
                let o = (oy * W + ox) * 3
                out[o] = UInt8(max(0, min(255, r)))
                out[o + 1] = UInt8(max(0, min(255, g)))
                out[o + 2] = UInt8(max(0, min(255, b)))
            }
        }
        return (out, W, H)
    }

    /// RMS loudness (0..1) of an app-audio buffer (16-bit int big/little endian, or float).
    private func rmsOf(_ sb: CMSampleBuffer) -> Double? {
        guard let fd = CMSampleBufferGetFormatDescription(sb),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fd),
              let block = CMSampleBufferGetDataBuffer(sb) else { return nil }
        let asbd = asbdPtr.pointee
        var length = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
              let raw = dataPtr, length > 0 else { return nil }
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let bigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        var sum = 0.0
        var count = 0
        if isFloat && asbd.mBitsPerChannel == 32 {
            let n = length / 4
            raw.withMemoryRebound(to: Float32.self, capacity: n) { p in
                for i in stride(from: 0, to: n, by: 2) { let v = Double(p[i]); sum += v * v; count += 1 }
            }
        } else if asbd.mBitsPerChannel == 16 {
            let n = length / 2
            raw.withMemoryRebound(to: Int16.self, capacity: n) { p in
                for i in stride(from: 0, to: n, by: 2) {
                    let s = bigEndian ? Int16(bigEndian: p[i]) : Int16(littleEndian: p[i])
                    let v = Double(s) / 32768
                    sum += v * v; count += 1
                }
            }
        } else {
            return nil
        }
        return count > 0 ? sqrt(sum / Double(count)) : nil
    }
}
