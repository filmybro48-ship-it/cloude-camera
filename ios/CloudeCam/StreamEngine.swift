import SwiftUI
import AVFoundation
import CoreImage
import Combine

/// Glues camera -> effects -> encoder -> network, and exposes UI state.
final class StreamEngine: ObservableObject {
    @Published var status = "Starting..."
    @Published var connected = false

    // capture format
    @Published var lens: Lens = .backWide { didSet { if lens != oldValue { lensOrCinematicChanged() } } }
    @Published var cinematic = false { didSet { if cinematic != oldValue { lensOrCinematicChanged() } } }
    @Published var mode = VideoMode(width: 1920, height: 1080) { didSet { if mode != oldValue { modeChanged() } } }
    @Published var fps = 30 { didSet { if fps != oldValue { reconfigure() } } }
    @Published var options: [ModeOption] = []
    /// Center Stage front camera crop: 0 16:9, 1 9:16, 2 1:1, 3 4:3, 4 3:4 (sensor crop, not rotation)
    @Published var crop = 0 { didSet { camera.setCrop(crop) } }
    /// 0 landscape, 1 portrait, 2 landscape flipped, 3 portrait flipped (no need to physically rotate the phone)
    @Published var orientation = 0 { didSet { camera.setRotation(CGFloat(orientation * 90)) } }
    @Published var mirrored = false { didSet { if mirrored != oldValue { reconfigure() } } }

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
    @Published var zoomRange: ClosedRange<Double> = 1...10
    @Published var lowLightBoost = true { didSet { camera.setLowLightBoost(lowLightBoost) } }
    @Published var videoHDR = false { didSet { camera.setVideoHDR(videoHDR); if videoHDR != oldValue { reconfigure() } } }
    @Published var centerStage = false { didSet { camera.setCenterStage(centerStage) } }
    @Published var zoom = 1.0 { didSet { camera.setZoom(CGFloat(zoom)) } }
    /// Flash/torch brightness 0...100 %
    @Published var torchPct = 0.0 { didSet { camera.setTorchLevel(Float(torchPct / 100)) } }
    @Published var lockExposure = false { didSet { applyExposure() } }
    @Published var lockFocus = false { didSet { applyFocus() } }
    @Published var dimScreen = false { didSet { setDim(dimScreen); if !dimScreen { lastActivity = CACurrentMediaTime() } } }
    /// Screen goes fully black (AMOLED pixels off) after one minute without a touch while streaming.
    @Published var autoDim = true
    private var lastActivity = CACurrentMediaTime()
    private var autoDimTimer: Timer?
    func touch() { lastActivity = CACurrentMediaTime() }
    private func startAutoDim() {
        autoDimTimer?.invalidate()
        autoDimTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.autoDim, self.connected, !self.dimScreen else { return }
            if CACurrentMediaTime() - self.lastActivity >= 60 { self.dimScreen = true }
        }
    }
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
    private var lastKeyRequest = 0.0
    private let countLock = NSLock()
    private var capCount = 0, encCount = 0, dropCount = 0
    private var droppedFps = 0
    private var encW = 0, encH = 0
    private var capFps = 0, encFps = 0
    private var lastDiag = ""

    var addresses: [String] { TransportServer.localIPv4Addresses() }
    var fpsOptions: [Int] { options.first(where: { $0.mode == mode })?.fps ?? [30] }

    init() {
        defer { startAutoDim() }
        encoder.onFrame = { [weak self] data, isKey, pts in
            guard let self else { return }
            self.countLock.lock(); self.encCount += 1; self.countLock.unlock()
            let pkt = makeVideoPacket(annexB: data, isKey: isKey, ptsUs: pts)
            if !self.server.send(pkt, droppable: !isKey) {
                self.countLock.lock(); self.dropCount += 1; self.countLock.unlock()
                // A dropped P-frame breaks the chain: ask for a key frame, but at most once a second
                // (asking for one on every drop floods the link with big frames and cuts the frame rate).
                let now = CACurrentMediaTime()
                if now - self.lastKeyRequest > 1 { self.lastKeyRequest = now; self.encoder.requestKeyFrame() }
            }
        }
        camera.onFrame = { [weak self] pb, pts in
            guard let self, self.server.isConnected else { return }
            self.countLock.lock(); self.capCount += 1; self.countLock.unlock()
            let out = self.effects.process(pb, fps: self.fps)
            let w = CVPixelBufferGetWidth(out), h = CVPixelBufferGetHeight(out)
            self.countLock.lock()
            let changed = (w != self.encW || h != self.encH)
            if changed { self.encW = w; self.encH = h }
            self.countLock.unlock()
            if changed {   // real buffer size differs from what the encoder/PC were told (rotation, square-sensor crop...)
                DispatchQueue.main.async { self.reconfigureEncoder() }
                return
            }
            self.encoder.encode(out, pts: pts)
        }
        camera.onHardwareZoom = { [weak self] v in self?.zoom = v }
        camera.onHardwareAperture = { [weak self] v in
            guard let self, self.cinematicActive else { return }
            self.aperture = min(max(v, self.apertureRange.lowerBound), self.apertureRange.upperBound)
        }
        server.onConnect = { [weak self] in
            DispatchQueue.main.async { self?.connected = true; self?.lastActivity = CACurrentMediaTime(); self?.status = "PC connected" }
            self?.sendHello()
            DispatchQueue.main.async { self?.sendState() }
            self?.encoder.requestKeyFrame()
        }
        server.onDisconnect = { [weak self] in
            DispatchQueue.main.async { self?.connected = false; self?.status = "Waiting for PC" }
        }
        server.onControl = { [weak self] data in
            guard let s = String(data: data, encoding: .utf8) else { return }
            if s.contains("\"keyframe\"") { self?.encoder.requestKeyFrame() }
            if s.contains("\"codec\"") && s.contains("h264") && !s.contains("\"set\"") {
                DispatchQueue.main.async { self?.codec = .h264 }
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let cmd = obj["cmd"] as? String {
                DispatchQueue.main.async {
                    switch cmd {
                    case "set": if let k = obj["key"] as? String, let v = obj["value"] { self?.applyRemote(k, v) }
                    case "focus": if let x = obj["x"] as? Double, let y = obj["y"] as? Double { self?.tapFocus(CGPoint(x: x, y: y)) }
                    case "state": self?.sendState()
                    case "reset": self?.resetDefaults()
                    default: break
                    }
                }
            }
        }
        objectWillChange
            .sink { [weak self] _ in
                guard let self, !self.statePending else { return }
                self.statePending = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.statePending = false; self.sendState() }
            }.store(in: &bag)
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.countLock.lock()
            let c = self.capCount, e = self.encCount, dr = self.dropCount
            self.capCount = 0; self.encCount = 0; self.dropCount = 0
            self.droppedFps = dr
            self.countLock.unlock()
            self.capFps = c; self.encFps = e
            self.sendState()
        }
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.thermalState = ProcessInfo.processInfo.thermalState
            self?.objectWillChange.send()
        }
        UIApplication.shared.isIdleTimerDisabled = true   // keep the phone awake while streaming
        camera.requestAccess { [weak self] ok in
            guard let self else { return }
            if ok {
                self.server.start()
                self.started = true
                self.refreshOptions()
                self.reconfigure()
                self.status = "Waiting for PC"
            } else { self.status = "Camera permission denied" }
        }
    }

    // MARK: capability handling

    private func refreshOptions() {
        options = CameraController.availableModes(lens: lens, cinematic: cinematic)
        if options.isEmpty { status = cinematic ? "No Cinematic formats on \(lens.rawValue) (iOS 26 needed)" : "No video formats found" }
        suppress = true
        if !options.contains(where: { $0.mode == mode }) {
            // prefer 1080p, else the largest
            mode = options.first(where: { $0.mode.height == 1080 })?.mode ?? options.last?.mode ?? mode
        }
        if !fpsOptions.contains(fps) { fps = fpsOptions.contains(30) ? 30 : (fpsOptions.first ?? 30) }
        suppress = false
    }

    private func lensOrCinematicChanged() {
        if cinematic && lens != .backWide && lens != .front {
            suppress = true; lens = .backWide; suppress = false
        }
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
        camera.setStabilization(Self.stabModes[stabilization].1)
        camera.setRotation(CGFloat(orientation * 90))
        camera.setCrop(crop)
        camera.configure(lens: lens, cinematic: cinematic, mode: mode, fps: fps, hdr: videoHDR,
                         mirrored: mirrored) { [weak self] r in
            guard let self else { return }
            self.cinematicActive = r.cinematicActive
            if let range = r.apertureRange {
                self.apertureRange = Double(range.lowerBound)...Double(range.upperBound)
                self.aperture = Double(r.apertureDefault ?? range.lowerBound)
            }
            if self.cinematic && !r.cinematicActive && r.ok {
                self.lastDiag = r.diag
                self.status = "Cinematic OFF: iOS refused it for \(self.lens.rawValue) \(self.mode.label)@\(self.fps) [\(r.diag)]"
            } else if r.cinematicActive { self.status = "Cinematic ON" }
            if !r.ok { self.status = "\(self.lens.rawValue) can't do \(self.mode.label)@\(self.fps)"; return }
            self.reconfigureEncoder()
            self.camera.setZoom(CGFloat(self.zoom))
            self.camera.setExposureBias(Float(self.exposureBias))
            self.applyExposure(); self.applyFocus(); self.applyWB()
            self.zoomRange = self.camera.zoomRange
        }
    }

    private func reconfigureEncoder() {
        guard started else { return }
        countLock.lock(); let sw = encW > 0 ? encW : mode.width, sh = encH > 0 ? encH : mode.height; countLock.unlock()
        let pixels = Double(sw * sh)
        let bpp = codec == .hevc ? 0.05 : 0.09
        let auto = min(120, max(6, pixels * Double(fps) * bpp / 1_000_000))
        effectiveBitrateMbps = autoBitrate ? auto : bitrateMbps
        encoder.configure(codec: codec, width: sw, height: sh, fps: fps,
                          bitrate: Int(effectiveBitrateMbps * 1_000_000))
        server.sendBudgetBytes = max(400_000, Int(effectiveBitrateMbps * 1_000_000 / 8 * 0.4))   // ~400 ms of data
        sendHello()
    }

    private var streamW: Int { countLock.lock(); defer { countLock.unlock() }; return encW > 0 ? encW : mode.width }
    private var streamH: Int { countLock.lock(); defer { countLock.unlock() }; return encH > 0 ? encH : mode.height }

    private func sendHello() {
        let json = "{\"v\":1,\"name\":\"\(UIDevice.current.name)\",\"width\":\(streamW),\"height\":\(streamH),\"fps\":\(fps),\"codec\":\"\(codec.wire)\"}"
        server.send(makePacket(type: .hello, payload: Data(json.utf8)), droppable: false)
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

    private var savedBrightness: CGFloat = 0.5
    private func setDim(_ on: Bool) {
        if on { savedBrightness = UIScreen.main.brightness; UIScreen.main.brightness = 0 }
        else { UIScreen.main.brightness = savedBrightness }
    }

    /// Back to a clean, low-latency baseline (keeps lens/resolution/codec).
    func resetDefaults() {
        zoom = 1; exposureBias = 0; manualExposure = false; manualFocus = false; manualWB = false
        lockExposure = false; lockFocus = false; torchPct = 0
        background = .none; brightness = 0; saturation = 1; contrast = 1; sharpness = 0; lutIntensity = 1
        stabilization = 0; lowLightBoost = true; videoHDR = false; centerStage = false
        orientation = 0; crop = 0; mirrored = false; dimScreen = false
    }
    private func applyWB() {
        if manualWB { camera.setManualWhiteBalance(kelvin: Float(kelvin)) } else { camera.setAutoWhiteBalance() }
    }

    func tapFocus(_ normalized: CGPoint) { camera.focus(at: normalized, cinematic: cinematicActive) }

    func setReplacementImage(_ ui: UIImage?) {
        let ci = ui.flatMap { CIImage(image: $0) }
        effects.update { $0.replacementImage = ci }
    }

    func importLUT(from url: URL) {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let lut = CubeLUTParser.parse(text) else { status = "Invalid .cube file"; return }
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
        case "lens": if let s = v as? String, let l = Lens(rawValue: s) { lens = l }
        case "cinematic": cinematic = b
        case "mode":
            if let s = v as? String, let o = options.first(where: { $0.mode.id == s }) { mode = o.mode }
        case "fps": if let n { let f = Int(n); if fpsOptions.contains(f) { fps = f } }
        case "codec": if let s = v as? String { codec = (s == "H.264") ? .h264 : .hevc }
        case "autoBitrate": autoBitrate = b
        case "bitrate": if let n { bitrateMbps = n }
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
        let d: [String: Any] = [
            "lens": lens.rawValue, "lenses": Lens.allCases.map(\.rawValue),
            "cinematic": cinematic, "cinematicActive": cinematicActive,
            "mode": mode.id, "modes": options.map { $0.mode.id }, "modeLabels": options.map { $0.mode.label },
            "fps": fps, "fpsOptions": fpsOptions,
            "codec": codec.rawValue, "autoBitrate": autoBitrate, "bitrate": bitrateMbps, "effBitrate": effectiveBitrateMbps,
            "stab": stabilization, "stabActive": camera.activeStabName, "zMin": zoomRange.lowerBound, "zMax": zoomRange.upperBound, "lowLight": lowLightBoost, "hdr": videoHDR, "centerStage": centerStage,
            "zoom": zoom, "torchPct": torchPct, "lockExposure": lockExposure, "lockFocus": lockFocus, "dim": dimScreen, "autoDim": autoDim, "contrast": contrast, "sharp": sharpness, "crop": crop, "dropped": droppedFps, "ev": exposureBias,
            "manualExp": manualExposure, "iso": iso, "shutter": shutterDenominator,
            "manualFocus": manualFocus, "focus": focusPosition, "manualWB": manualWB, "kelvin": kelvin,
            "aperture": aperture, "apMin": apertureRange.lowerBound, "apMax": apertureRange.upperBound,
            "angle": orientation, "capFps": capFps, "encFps": encFps, "encW": encW, "encH": encH, "mirror": mirrored,
            "bg": background.rawValue, "blur": blurRadius, "bright": brightness, "sat": saturation,
            "status": status + (thermalState.rawValue >= 2 ? "  [PHONE HOT - lower fps/resolution or turn on Dim screen]" : ""), "note": camera.unsupportedNote, "hdrActive": camera.hdrActive, "lowLightActive": camera.lowLightActive,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: d) else { return }
        server.send(makePacket(type: .state, payload: data), droppable: false)
    }
}
