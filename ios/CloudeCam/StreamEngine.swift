import SwiftUI
import AVFoundation
import CoreImage
import Combine

/// Glues camera -> effects -> encoder -> network, and exposes UI state.
/// Published properties are only touched on the main thread.
final class StreamEngine: ObservableObject {
    @Published var status = "Starting..."
    @Published var connected = false

    // capture format
    @Published var lens: Lens = .backWide { didSet { if lens != oldValue { lensOrCinematicChanged() } } }
    @Published var cinematic = false { didSet { if cinematic != oldValue { lensOrCinematicChanged() } } }
    @Published var lenses: [Lens] = []
    @Published var mode = VideoMode(width: 1920, height: 1080) { didSet { if mode != oldValue { modeChanged() } } }
    @Published var fps = 30 { didSet { if fps != oldValue { reconfigure() } } }
    @Published var options: [ModeOption] = []
    /// Square-sensor front camera crop: 0 16:9, 1 9:16, 2 1:1, 3 4:3, 4 3:4 (a sensor crop, not a rotation)
    @Published var crop = 0 { didSet { camera.setCrop(crop) } }
    /// Extra rotation in quarter turns, for a phone mounted another way.
    @Published var orientation = 0 { didSet { camera.setRotation(CGFloat(orientation * 90)) } }
    @Published var mirrored = false { didSet { camera.setMirrored(mirrored) } }

    // encoder
    @Published var codec: VideoCodec = .hevc { didSet { if codec != oldValue { reconfigureEncoder() } } }
    @Published var autoBitrate = true { didSet { reconfigureEncoder() } }
    @Published var bitrateMbps = 30.0 { didSet { if !autoBitrate { reconfigureEncoder() } } }
    @Published var effectiveBitrateMbps = 0.0

    // cinematic aperture (software f-number)
    @Published var cinematicActive = false
    @Published var aperture = 2.8 { didSet { camera.setSimulatedAperture(Float(aperture)) } }
    @Published var apertureRange: ClosedRange<Double> = 1.4...16

    // camera controls
    static let stabModes: [(String, AVCaptureVideoStabilizationMode)] = [
        ("Off", .off), ("Low Latency", .lowLatency), ("Standard", .standard), ("Cinematic", .cinematic), ("Cinematic Extended", .cinematicExtended),
        ("Cinematic Ext. Enhanced", .cinematicExtendedEnhanced), ("Preview Optimized", .previewOptimized), ("Auto", .auto)]
    /// Index into stabModes. Off by default: every stabilization mode except Off buffers frames and adds latency.
    @Published var stabilization = 0 { didSet { camera.setStabilization(Self.stabModes[max(0, min(Self.stabModes.count - 1, stabilization))].1) } }
    /// Values read back from the camera (zoom range, notes, what is really active).
    @Published var cam = CameraController.Status()
    var zoomRange: ClosedRange<Double> { cam.zoomLow...cam.zoomHigh }
    @Published var lowLightBoost = true { didSet { camera.setLowLightBoost(lowLightBoost) } }
    @Published var videoHDR = false { didSet { camera.setVideoHDR(videoHDR); if videoHDR != oldValue { reconfigure() } } }
    @Published var centerStage = false { didSet { camera.setCenterStage(centerStage); if centerStage != oldValue { reconfigure() } } }
    @Published var zoom = 1.0 { didSet { camera.setZoom(CGFloat(zoom)) } }
    /// Flash/torch brightness 0...100 %
    @Published var torchPct = 0.0 { didSet { camera.setTorchLevel(Float(torchPct / 100)) } }
    @Published var lockExposure = false { didSet { applyExposure() } }
    @Published var lockFocus = false { didSet { applyFocus() } }
    @Published var dimScreen = false { didSet { setDim(dimScreen); if !dimScreen { lastActivity = CACurrentMediaTime() } } }
    /// Screen goes fully black (AMOLED pixels off) after one minute without a touch while streaming.
    @Published var autoDim = true
    @Published var exposureBias = 0.0 { didSet { camera.setExposureBias(Float(exposureBias)) } }
    @Published var manualExposure = false { didSet { applyExposure() } }
    @Published var iso = 200.0 { didSet { applyExposure() } }
    @Published var shutterDenominator = 60.0 { didSet { applyExposure() } }
    @Published var manualFocus = false { didSet { applyFocus() } }
    @Published var focusPosition = 0.5 { didSet { applyFocus() } }
    @Published var manualWB = false { didSet { applyWB() } }
    @Published var kelvin = 5000.0 { didSet { applyWB() } }

    // effects
    @Published var background: BackgroundMode = .none { didSet { effects.update { $0.background = self.background } } }
    @Published var blurRadius = 18.0 { didSet { effects.update { $0.blurRadius = self.blurRadius } } }
    @Published var lutName: String?
    @Published var lutIntensity = 1.0 { didSet { effects.update { $0.lutIntensity = self.lutIntensity } } }
    @Published var brightness = 0.0 { didSet { effects.update { $0.brightness = self.brightness } } }
    @Published var saturation = 1.0 { didSet { effects.update { $0.saturation = self.saturation } } }
    @Published var contrast = 1.0 { didSet { effects.update { $0.contrast = self.contrast } } }
    @Published var sharpness = 0.0 { didSet { effects.update { $0.sharpness = self.sharpness } } }

    let camera = CameraController()
    private let encoder = VideoEncoder()
    private let effects = EffectsProcessor()
    private let server = TransportServer()
    private var started = false
    private var suppress = false
    private var bag = Set<AnyCancellable>()
    private var statePending = false
    private(set) var thermalState = ProcessInfo.processInfo.thermalState
    private var lastActivity = CACurrentMediaTime()
    private var autoDimTimer: Timer?
    private var savedBrightness: CGFloat?
    private var wasInBackground = false
    private var lastEncoderRestart = 0.0
    private struct EncoderConfig: Equatable { let codec: VideoCodec; let width, height, fps: Int }
    private var encoderConfig: EncoderConfig?
    private var capFps = 0, encFps = 0, droppedFps = 0

    // Shared with the capture, encoder and network threads; guarded by `lock`.
    private let lock = NSLock()
    private var capCount = 0, encCount = 0, dropCount = 0
    private var encW = 0, encH = 0
    private var frameFps = 30
    private var needKey = true
    private var lastKeyRequest = 0.0
    private var helloSent = false

    var addresses: [String] { TransportServer.localIPv4Addresses() }
    var fpsOptions: [Int] { options.first(where: { $0.mode == mode })?.fps ?? [30] }

    init() {
        encoder.onFrame = { [weak self] data, isKey, pts in self?.transmit(data, isKey: isKey, pts: pts) }
        encoder.onError = { [weak self] in DispatchQueue.main.async { self?.restartEncoder() } }
        camera.onFrame = { [weak self] pb, pts in self?.captured(pb, pts: pts) }
        camera.onHardwareZoom = { [weak self] v in self?.zoom = v }
        camera.onHardwareAperture = { [weak self] v in
            guard let self, self.cinematicActive else { return }
            self.aperture = min(max(v, self.apertureRange.lowerBound), self.apertureRange.upperBound)
        }
        server.onConnect = { [weak self] in self?.pcConnected() }
        server.onDisconnect = { [weak self] in
            DispatchQueue.main.async { self?.connected = false; self?.status = "Waiting for PC" }
        }
        server.onControl = { [weak self] data in self?.handleControl(data) }
        objectWillChange
            .sink { [weak self] _ in
                guard let self, !self.statePending else { return }
                self.statePending = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.statePending = false; self.sendState() }
            }.store(in: &bag)
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        observeApp()
        UIApplication.shared.isIdleTimerDisabled = true   // keep the phone awake while streaming
        startAutoDim()
        camera.requestAccess { [weak self] ok in
            guard let self else { return }
            if ok {
                self.server.start()
                self.started = true
                self.lenses = Lens.available(cinematic: self.cinematic)
                self.refreshOptions()
                self.status = "Waiting for PC"
                self.reconfigure()
            } else { self.status = "Camera permission denied (allow it in Settings > CloudeCam)" }
        }
    }

    private func observeApp() {
        let center = NotificationCenter.default
        center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.thermalState = ProcessInfo.processInfo.thermalState
            self?.objectWillChange.send()
        }
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            if let b = self?.savedBrightness { UIScreen.main.brightness = b }   // never leave the phone dark outside the app
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.wasInBackground = true
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.becameActive()
        }
    }

    private func becameActive() {
        if dimScreen { UIScreen.main.brightness = 0 }
        guard started, wasInBackground else { return }
        wasInBackground = false
        camera.resume()
        reconfigureEncoder(force: true)   // iOS invalidates hardware encoders while the app is in the background
    }

    // MARK: video path

    private func captured(_ pb: CVPixelBuffer, pts: CMTime) {   // capture queue
        guard server.isConnected else { return }
        lock.lock(); capCount += 1; let rate = frameFps; lock.unlock()
        let out = effects.process(pb, fps: rate)
        let w = CVPixelBufferGetWidth(out), h = CVPixelBufferGetHeight(out)
        lock.lock()
        let changed = w != encW || h != encH
        if changed { encW = w; encH = h }
        lock.unlock()
        if changed {   // the real picture differs from what the encoder and PC were told (mode, rotation, crop)
            DispatchQueue.main.async { self.reconfigureEncoder() }
            return
        }
        encoder.encode(out, pts: pts)
    }

    private func transmit(_ data: Data, isKey: Bool, pts: UInt64) {   // encoder thread
        lock.lock(); encCount += 1; let waiting = needKey && !isKey; let ready = helloSent; lock.unlock()
        guard ready else { return }     // the PC must learn size and codec before the first frame
        if !waiting && server.send(makeVideoPacket(annexB: data, isKey: isKey, ptsUs: pts), droppable: !isKey) {
            if isKey { lock.lock(); needKey = false; lock.unlock() }
            return
        }
        // A missing frame breaks the chain: hold back until the next key frame (asked for at most once a second).
        lock.lock()
        needKey = true
        dropCount += 1
        let now = CACurrentMediaTime()
        let ask = now - lastKeyRequest > 1
        if ask { lastKeyRequest = now }
        lock.unlock()
        if ask { encoder.requestKeyFrame() }
    }

    // MARK: PC link

    private func pcConnected() {   // network queue
        lock.lock(); needKey = true; helloSent = false; lock.unlock()
        DispatchQueue.main.async {
            self.connected = true
            self.lastActivity = CACurrentMediaTime()
            self.status = self.cinematicActive ? "Cinematic ON" : "PC connected"
            self.sendHello()
            self.sendState()
            self.encoder.requestKeyFrame()
        }
    }

    private func handleControl(_ data: Data) {   // network queue
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let cmd = obj["cmd"] as? String else { return }
        if cmd == "keyframe" { encoder.requestKeyFrame(); return }
        DispatchQueue.main.async {
            switch cmd {
            case "codec": if obj["value"] as? String == "h264" { self.codec = .h264 }
            case "set": if let k = obj["key"] as? String, let v = obj["value"] { self.applyRemote(k, v) }
            case "focus":
                if let x = obj["x"] as? Double, let y = obj["y"] as? Double {
                    // "picture": the point is on the video as shown; otherwise it is in sensor coordinates (older PC apps).
                    if obj["picture"] as? Bool == true { self.tapPicture(CGPoint(x: x, y: y)) }
                    else { self.tapFocus(CGPoint(x: x, y: y)) }
                }
            case "state": self.sendState()
            case "reset": self.resetDefaults()
            default: break
            }
        }
    }

    private func tick() {
        lock.lock()
        capFps = capCount; encFps = encCount; droppedFps = dropCount
        capCount = 0; encCount = 0; dropCount = 0
        lock.unlock()
        refreshStatus()
        sendState()
    }

    private func refreshStatus() {
        camera.readStatus { [weak self] s in
            if let self, s != self.cam { self.cam = s }
        }
    }

    // MARK: capability handling

    private func refreshOptions() {
        options = CameraController.availableModes(lens: lens, cinematic: cinematic)
        if options.isEmpty { status = "No video formats found for \(lens.rawValue)" }
        suppress = true
        if !options.contains(where: { $0.mode == mode }) {
            // prefer 1080p, else the largest
            mode = options.first(where: { $0.mode.height == 1080 })?.mode ?? options.last?.mode ?? mode
        }
        if !fpsOptions.contains(fps) { fps = fpsOptions.contains(30) ? 30 : (fpsOptions.first ?? 30) }
        suppress = false
    }

    private func lensOrCinematicChanged() {
        if suppress { return }
        suppress = true
        if cinematic && CameraController.availableModes(lens: lens == .front ? .front : .backWide, cinematic: true).isEmpty {
            cinematic = false
        }
        lenses = Lens.available(cinematic: cinematic)
        if !lenses.contains(lens), let first = lenses.first { lens = first }
        zoom = 1
        suppress = false
        refreshOptions()
        reconfigure()
    }

    private func modeChanged() {
        if suppress { return }
        if !fpsOptions.contains(fps) {
            suppress = true; fps = fpsOptions.contains(30) ? 30 : (fpsOptions.first ?? 30); suppress = false
        }
        reconfigure()
    }

    private func reconfigure() {
        guard started, !suppress else { return }
        let (lens, cinematic, mode, fps) = (self.lens, self.cinematic, self.mode, self.fps)
        camera.configure(lens: lens, cinematic: cinematic, mode: mode, fps: fps, hdr: videoHDR) { [weak self] r in
            guard let self else { return }
            self.cinematicActive = r.cinematicActive
            if let range = r.apertureRange {
                let lo = Double(range.lowerBound), hi = Double(range.upperBound)
                self.apertureRange = lo...max(lo + 0.1, hi)
                self.aperture = min(max(self.aperture, lo), hi)
            }
            guard r.ok else { self.status = "\(lens.rawValue) can't do \(mode.label)@\(fps)"; return }
            if r.cinematicActive { self.status = "Cinematic ON" }
            else if cinematic { self.status = "Cinematic OFF: iOS refused it for \(lens.rawValue) \(mode.label)@\(fps) [\(r.diag)]" }
            else { self.status = self.connected ? "PC connected" : "Waiting for PC" }
            self.lock.lock(); self.encW = 0; self.encH = 0; self.lock.unlock()
            if !self.server.isConnected { self.reconfigureEncoder() }
            self.encoder.requestKeyFrame()
            self.camera.setZoom(CGFloat(self.zoom))
            self.camera.setExposureBias(Float(self.exposureBias))
            self.applyExposure(); self.applyFocus(); self.applyWB()
            self.refreshStatus()
        }
    }

    /// Matches the encoder to the real camera frames. Size, codec or fps changes rebuild it; bitrate is applied live.
    private func reconfigureEncoder(force: Bool = false) {
        guard started else { return }
        lock.lock()
        let w = encW > 0 ? encW : mode.width, h = encH > 0 ? encH : mode.height
        frameFps = fps
        lock.unlock()
        let bpp = codec == .hevc ? 0.05 : 0.09
        let auto = min(120, max(6, Double(w * h) * Double(fps) * bpp / 1_000_000))
        effectiveBitrateMbps = autoBitrate ? auto : bitrateMbps
        let bits = Int(effectiveBitrateMbps * 1_000_000)
        server.sendBudgetBytes = max(400_000, bits / 20)   // ~400 ms of data
        let config = EncoderConfig(codec: codec, width: w, height: h, fps: fps)
        if !force && config == encoderConfig { encoder.setBitrate(bits); return }
        encoderConfig = config
        if !encoder.configure(codec: codec, width: w, height: h, fps: fps, bitrate: bits, willStart: { self.sendHello() }) {
            encoderConfig = nil
            status = "This iPhone can't encode \(codec.rawValue) \(w)x\(h)@\(fps)"
        }
    }

    private func restartEncoder() {
        let now = CACurrentMediaTime()
        guard now - lastEncoderRestart > 1 else { return }
        lastEncoderRestart = now
        reconfigureEncoder(force: true)
    }

    private func sendHello() {
        let hello: [String: Any] = [
            "v": 1, "name": UIDevice.current.name,
            "width": encoderConfig?.width ?? mode.width, "height": encoderConfig?.height ?? mode.height,
            "fps": encoderConfig?.fps ?? fps, "codec": (encoderConfig?.codec ?? codec).wire,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: hello) else { return }
        if server.send(makePacket(type: .hello, payload: data), droppable: false) {
            lock.lock(); helloSent = true; lock.unlock()
        }
    }

    // MARK: manual controls

    private func applyExposure() {
        if manualExposure { camera.setManualExposure(iso: Float(iso), shutterDenominator: shutterDenominator) }
        else if lockExposure { camera.setLockExposure(true) }
        else { camera.setAutoExposure() }
    }
    private func applyFocus() {
        if manualFocus { camera.setManualFocus(Float(focusPosition)) }
        else if lockFocus { camera.setLockFocus(true) }
        else { camera.setAutoFocus() }
    }
    private func applyWB() {
        if manualWB { camera.setManualWhiteBalance(kelvin: Float(kelvin)) } else { camera.setAutoWhiteBalance() }
    }

    func tapFocus(_ devicePoint: CGPoint) {
        guard !manualFocus else { return }
        camera.focus(at: devicePoint, lock: lockFocus)
    }

    private func tapPicture(_ point: CGPoint) {
        guard !manualFocus else { return }
        camera.focus(atPicturePoint: point, lock: lockFocus)
    }

    // MARK: screen

    func touch() { lastActivity = CACurrentMediaTime() }

    private func startAutoDim() {
        autoDimTimer?.invalidate()
        autoDimTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.autoDim, self.connected, !self.dimScreen else { return }
            if CACurrentMediaTime() - self.lastActivity >= 60 { self.dimScreen = true }
        }
    }

    private func setDim(_ on: Bool) {
        if on {
            if savedBrightness == nil { savedBrightness = UIScreen.main.brightness }
            UIScreen.main.brightness = 0
        } else if let b = savedBrightness {
            UIScreen.main.brightness = b
            savedBrightness = nil
        }
    }

    /// Back to a clean, low-latency baseline (keeps lens/resolution/codec).
    func resetDefaults() {
        zoom = 1; exposureBias = 0; manualExposure = false; manualFocus = false; manualWB = false
        lockExposure = false; lockFocus = false; torchPct = 0
        background = .none; brightness = 0; saturation = 1; contrast = 1; sharpness = 0; lutIntensity = 1; blurRadius = 18
        stabilization = 0; lowLightBoost = true; videoHDR = false; centerStage = false
        orientation = 0; crop = 0; mirrored = false; dimScreen = false
    }

    // MARK: effects

    func setReplacementImage(_ ui: UIImage?) {
        let ci = ui.flatMap { img -> CIImage? in
            // Draw it upright (photos store their rotation as metadata) and no larger than 4K.
            let scale = min(1, 3840 / max(img.size.width, img.size.height, 1))
            let size = CGSize(width: img.size.width * scale, height: img.size.height * scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let upright = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                img.draw(in: CGRect(origin: .zero, size: size))
            }
            return CIImage(image: upright)
        }
        effects.update { $0.replacementImage = ci }
    }

    func importLUT(from url: URL) {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1))
        guard let text, let lut = CubeLUTParser.parse(text) else { status = "Invalid .cube file"; return }
        effects.update { $0.lut = lut }
        lutName = url.deletingPathExtension().lastPathComponent
    }

    func clearLUT() {
        effects.update { $0.lut = nil }
        lutName = nil
    }

    // MARK: remote control from the PC app

    private func num(_ v: Any) -> Double? {
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let b = v as? Bool { return b ? 1 : 0 }
        if let s = v as? String { return Double(s) }
        return nil
    }

    func applyRemote(_ key: String, _ v: Any) {
        let n = num(v)
        let b = (n ?? 0) != 0
        switch key {
        case "lens": if let s = v as? String, let l = Lens(rawValue: s), lenses.contains(l) { lens = l }
        case "cinematic": cinematic = b
        case "mode":
            if let s = v as? String, let o = options.first(where: { $0.mode.id == s }) { mode = o.mode }
        case "fps": if let n { let f = Int(n); if fpsOptions.contains(f) { fps = f } }
        case "codec": if let s = v as? String { codec = (s == "H.264") ? .h264 : .hevc }
        case "autoBitrate": autoBitrate = b
        case "bitrate": if let n { bitrateMbps = max(1, min(400, n)) }
        case "stab": if let n { stabilization = max(0, min(Self.stabModes.count - 1, Int(n))) }
        case "lowLight": lowLightBoost = b
        case "hdr": videoHDR = b
        case "centerStage": centerStage = b
        case "zoom": if let n { zoom = n }
        case "torchPct": if let n { torchPct = max(0, min(100, n)) }
        case "lockExposure": lockExposure = b
        case "lockFocus": lockFocus = b
        case "dim": dimScreen = b
        case "autoDim": autoDim = b; lastActivity = CACurrentMediaTime()
        case "contrast": if let n { contrast = n }
        case "sharp": if let n { sharpness = n }
        case "crop": if let n { crop = max(0, min(4, Int(n))) }
        case "ev": if let n { exposureBias = n }
        case "manualExp": manualExposure = b
        case "iso": if let n { iso = n }
        case "shutter": if let n { shutterDenominator = n }
        case "manualFocus": manualFocus = b
        case "focus": if let n { focusPosition = n }
        case "manualWB": manualWB = b
        case "kelvin": if let n { kelvin = n }
        case "aperture": if let n { aperture = n }
        case "angle": if let n { orientation = max(0, min(3, Int(n))) }
        case "mirror": mirrored = b
        case "bg": if let s = v as? String, let m = BackgroundMode(rawValue: s) { background = m }
        case "blur": if let n { blurRadius = n }
        case "bright": if let n { brightness = n }
        case "sat": if let n { saturation = n }
        default: break
        }
    }

    /// Full snapshot of every control so the PC app can mirror the phone UI.
    func sendState() {
        guard server.isConnected else { return }
        let hot = thermalState.rawValue >= 2 ? "  [PHONE HOT - lower fps/resolution or turn on Dim screen]" : ""
        let shownStatus = status + hot
        let d: [String: Any] = [
            "lens": lens.rawValue, "lenses": lenses.map(\.rawValue),
            "cinematic": cinematic, "cinematicActive": cinematicActive,
            "mode": mode.id, "modes": options.map { $0.mode.id }, "modeLabels": options.map { $0.mode.label },
            "fps": fps, "fpsOptions": fpsOptions,
            "codec": codec.rawValue, "autoBitrate": autoBitrate, "bitrate": bitrateMbps, "effBitrate": effectiveBitrateMbps,
            "stab": stabilization, "stabActive": cam.stabilization, "zMin": zoomRange.lowerBound, "zMax": zoomRange.upperBound,
            "lowLight": lowLightBoost, "hdr": videoHDR, "centerStage": centerStage,
            "zoom": zoom, "torchPct": torchPct, "lockExposure": lockExposure, "lockFocus": lockFocus, "dim": dimScreen, "autoDim": autoDim,
            "contrast": contrast, "sharp": sharpness, "crop": crop, "dropped": droppedFps, "ev": exposureBias,
            "manualExp": manualExposure, "iso": iso, "shutter": shutterDenominator,
            "manualFocus": manualFocus, "focus": focusPosition, "manualWB": manualWB, "kelvin": kelvin,
            "aperture": aperture, "apMin": apertureRange.lowerBound, "apMax": apertureRange.upperBound,
            "angle": orientation, "capFps": capFps, "encFps": encFps,
            "encW": encoderConfig?.width ?? mode.width, "encH": encoderConfig?.height ?? mode.height, "mirror": mirrored,
            "bg": background.rawValue, "blur": blurRadius, "bright": brightness, "sat": saturation,
            "status": shownStatus,
            "note": cam.note, "hdrActive": cam.hdr, "lowLightActive": cam.lowLight,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: d) else { return }
        server.send(makePacket(type: .state, payload: data), droppable: false)
    }
}
