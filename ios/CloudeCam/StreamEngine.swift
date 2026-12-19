import SwiftUI
import AVFoundation
import CoreImage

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
    @Published var rotate180 = false { didSet { if rotate180 != oldValue { reconfigure() } } }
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
    @Published var stabilization = 1 { didSet { camera.setStabilization([.auto, .standard, .cinematic, .off][stabilization]) } }
    @Published var lowLightBoost = true { didSet { camera.setLowLightBoost(lowLightBoost) } }
    @Published var videoHDR = false { didSet { camera.setVideoHDR(videoHDR) } }
    @Published var centerStage = false { didSet { camera.setCenterStage(centerStage) } }
    @Published var zoom = 1.0 { didSet { camera.setZoom(CGFloat(zoom)) } }
    @Published var torch = false { didSet { camera.setTorch(torch) } }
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

    let camera = CameraController()
    private let encoder = VideoEncoder()
    private let effects = EffectsProcessor()
    private let server = TransportServer()
    private var started = false
    private var suppress = false

    var addresses: [String] { TransportServer.localIPv4Addresses() }
    var fpsOptions: [Int] { options.first(where: { $0.mode == mode })?.fps ?? [30] }

    init() {
        encoder.onFrame = { [weak self] data, isKey, pts in
            guard let self else { return }
            let pkt = makeVideoPacket(annexB: data, isKey: isKey, ptsUs: pts)
            if !self.server.send(pkt, droppable: !isKey) { self.encoder.requestKeyFrame() }
        }
        camera.onFrame = { [weak self] pb, pts in
            guard let self, self.server.isConnected else { return }
            let out = self.effects.process(pb, fps: self.fps)
            self.encoder.encode(out, pts: pts)
        }
        camera.onHardwareZoom = { [weak self] v in self?.zoom = v }
        camera.onHardwareAperture = { [weak self] v in
            guard let self, self.cinematicActive else { return }
            self.aperture = min(max(v, self.apertureRange.lowerBound), self.apertureRange.upperBound)
        }
        server.onConnect = { [weak self] in
            DispatchQueue.main.async { self?.connected = true; self?.status = "PC connected" }
            self?.sendHello()
            self?.encoder.requestKeyFrame()
        }
        server.onDisconnect = { [weak self] in
            DispatchQueue.main.async { self?.connected = false; self?.status = "Waiting for PC" }
        }
        server.onControl = { [weak self] data in
            guard let s = String(data: data, encoding: .utf8) else { return }
            if s.contains("\"keyframe\"") { self?.encoder.requestKeyFrame() }
            if s.contains("\"codec\"") && s.contains("h264") {
                DispatchQueue.main.async { self?.codec = .h264 }
            }
        }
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
        camera.configure(lens: lens, cinematic: cinematic, mode: mode, fps: fps,
                         rotate180: rotate180, mirrored: mirrored) { [weak self] r in
            guard let self else { return }
            self.cinematicActive = r.cinematicActive
            if let range = r.apertureRange {
                self.apertureRange = Double(range.lowerBound)...Double(range.upperBound)
                self.aperture = Double(r.apertureDefault ?? range.lowerBound)
            }
            if self.cinematic && !r.cinematicActive && r.ok {
                self.status = "Cinematic OFF: iOS refused it for \(self.lens.rawValue) \(self.mode.label)@\(self.fps) - try 30 fps"
            } else if r.cinematicActive { self.status = "Cinematic ON" }
            if !r.ok { self.status = "\(self.lens.rawValue) can't do \(self.mode.label)@\(self.fps)"; return }
            self.reconfigureEncoder()
            self.camera.setZoom(CGFloat(self.zoom))
        }
    }

    private func reconfigureEncoder() {
        guard started else { return }
        let pixels = Double(mode.width * mode.height)
        let bpp = codec == .hevc ? 0.05 : 0.09
        let auto = min(120, max(6, pixels * Double(fps) * bpp / 1_000_000))
        effectiveBitrateMbps = autoBitrate ? auto : bitrateMbps
        encoder.configure(codec: codec, width: mode.width, height: mode.height, fps: fps,
                          bitrate: Int(effectiveBitrateMbps * 1_000_000))
        sendHello()
    }

    private func sendHello() {
        let json = "{\"v\":1,\"name\":\"\(UIDevice.current.name)\",\"width\":\(mode.width),\"height\":\(mode.height),\"fps\":\(fps),\"codec\":\"\(codec.wire)\"}"
        server.send(makePacket(type: .hello, payload: Data(json.utf8)), droppable: false)
    }

    // MARK: manual controls

    private func applyExposure() {
        if manualExposure { camera.setManualExposure(iso: Float(iso), shutterDenominator: shutterDenominator) }
        else { camera.setAutoExposure() }
    }
    private func applyFocus() {
        if manualFocus { camera.setManualFocus(Float(focusPosition)) } else { camera.setAutoFocus() }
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
}
