import AVFoundation
import UIKit

enum Lens: String, CaseIterable, Identifiable {
    case backWide = "Main"
    case backUltraWide = "Ultra Wide"
    case backTele = "Telephoto"
    case front = "Front"

    var id: String { rawValue }

    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .backWide, .front: return .builtInWideAngleCamera
        case .backUltraWide: return .builtInUltraWideCamera
        case .backTele: return .builtInTelephotoCamera
        }
    }
    var position: AVCaptureDevice.Position { self == .front ? .front : .back }

    /// The iPhone 17-series front camera is a square-sensor "Center Stage" camera exposed as the front *Ultra Wide*.
    /// Older iPhones use TrueDepth / Wide. For Cinematic, pick whichever candidate actually offers Cinematic formats.
    func device(cinematic: Bool) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType]
        switch self {
        case .front: types = [.builtInUltraWideCamera, .builtInTrueDepthCamera, .builtInWideAngleCamera]
        case .backWide where cinematic: types = [.builtInDualWideCamera, .builtInTripleCamera, .builtInDualCamera, .builtInWideAngleCamera]
        default: return AVCaptureDevice.default(deviceType, for: .video, position: position)
        }
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: position).devices
        let ordered = types.compactMap { t in found.first { $0.deviceType == t } }
        if cinematic {
            return ordered.first(where: { d in d.formats.contains { $0.isCinematicVideoCaptureSupported } }) ?? ordered.first
        }
        return ordered.first
    }

    /// Lenses this iPhone really has. Cinematic exists only on the main and front cameras.
    static func available(cinematic: Bool) -> [Lens] {
        allCases.filter { lens in
            if cinematic && lens != .backWide && lens != .front { return false }
            return lens.device(cinematic: cinematic) != nil
        }
    }
}

/// Unlocks a device exactly once, from whichever of a completion handler or a safety timeout comes first.
private final class DeviceUnlocker: @unchecked Sendable {
    private let lock = NSLock()
    private var device: AVCaptureDevice?

    init(_ device: AVCaptureDevice) { self.device = device }

    func run() {
        lock.lock(); defer { lock.unlock() }
        device?.unlockForConfiguration()
        device = nil
    }
}

struct VideoMode: Hashable, Identifiable {
    let width: Int
    let height: Int
    var id: String { "\(width)x\(height)" }
    var label: String { width == 3840 && height == 2160 ? "4K" : "\(height)p" }
}

struct ModeOption: Hashable {
    let mode: VideoMode
    let fps: [Int]
}

/// Owns the AVCaptureSession. Frames are NV12 (video range) and delivered on `frameQueue`.
/// The session and the device are only touched on `sessionQueue`.
final class CameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                              AVCaptureSessionControlsDelegate {
    /// What the UI and the PC app show. Built on request so that no other thread reads the device.
    struct Status: Equatable {
        var stabilization = "-"
        var hdr = false
        var lowLight = false
        var note = ""
        var zoomLow = 1.0
        var zoomHigh = 10.0
    }

    struct ConfigureResult {
        var ok = false
        var cinematicActive = false
        var apertureRange: ClosedRange<Float>?
        var diag = ""
    }

    let session = AVCaptureSession()
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    /// Called on main when hardware Camera Control (iPhone 16/17) changes a value.
    var onHardwareZoom: ((Double) -> Void)?
    var onHardwareAperture: ((Double) -> Void)?

    private let sessionQueue = DispatchQueue(label: "cloudecam.session")
    private let frameQueue = DispatchQueue(label: "cloudecam.frames", qos: .userInteractive)
    private let output = AVCaptureVideoDataOutput()
    private let metadataOutput = AVCaptureMetadataOutput()
    private var input: AVCaptureDeviceInput?
    private var device: AVCaptureDevice?
    private var controlsInstalled = false
    private var shouldRun = false
    private var errorRestarts = 0
    private var stabilization: AVCaptureVideoStabilizationMode = .off
    /// Device zoom factor that corresponds to "1x" in the UI (the main camera sits at the first switch-over on virtual devices).
    private var baseZoom: CGFloat = 1
    private var rotation: CGFloat = 0           // the user's extra rotation, on top of the camera's own default
    private var mirrored = false
    private var lowLightWanted = true, hdrWanted = false, centerStageWanted = false
    private var torchLevel: Float = 0
    private var formatNotes: [String] = []      // requested features this camera/format can't do
    private var runtimeNote = ""
    private var lastFocusPoint = CGPoint(x: 0.5, y: 0.5)
    /// Cinematic Video is on: Apple forbids changing the focus mode (NSInvalidArgumentException) and drives focus itself.
    private var cinematicOn: Bool { input?.isCinematicVideoCaptureEnabled ?? false }

    // A new connection's own rotation gives upright landscape: 0 on most cameras, 270 on the iPhone 17 front camera.
    private var defaultAngle: CGFloat = 0
    private weak var angleConnection: AVCaptureConnection?

    // Square-sensor crop (front camera).
    private var cropIndex = 0
    private var ratioFlipped = UserDefaults.standard.bool(forKey: "ratioFlipped")
    private var cropRetried = false
    private var cropGeneration = 0
    private let cropLock = NSLock()
    private var cropCheck: Bool?        // guarded by cropLock: "the next frame should be wide / tall"

    // Preview rotation (main thread only).
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var previewDevice: AVCaptureDevice?
    private var previewCoordinator: AVCaptureDevice.RotationCoordinator?
    private var previewObservation: NSKeyValueObservation?

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] n in
            guard let self else { return }
            let reason = (n.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription ?? "unknown"
            self.sessionQueue.asyncAfter(deadline: .now() + 1) {
                self.runtimeNote = "Camera error: \(reason)"
                self.errorRestarts += 1
                if self.errorRestarts < 5 { self.startIfNeeded() }
            }
        }
        center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            self?.sessionQueue.async { self?.startIfNeeded() }
        }
    }

    func requestAccess(_ done: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { ok in DispatchQueue.main.async { done(ok) } }
    }

    /// Restart after returning to the app.
    func resume() {
        sessionQueue.async {
            self.errorRestarts = 0
            self.startIfNeeded()
        }
    }

    private func startIfNeeded() {
        if shouldRun && !session.isRunning { session.startRunning() }
    }

    // MARK: configuration

    func configure(lens: Lens, cinematic: Bool, mode: VideoMode, fps: Int, hdr: Bool,
                   completion: @escaping (ConfigureResult) -> Void) {
        sessionQueue.async {
            self.hdrWanted = hdr
            let result = self.build(lens: lens, cinematic: cinematic, mode: mode, fps: fps)
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func build(lens: Lens, cinematic: Bool, mode: VideoMode, fps: Int) -> ConfigureResult {
        var result = ConfigureResult()
        guard let dev = lens.device(cinematic: cinematic),
              let newInput = try? AVCaptureDeviceInput(device: dev) else { return result }
        armCropCheck(nil)
        // Center Stage restricts formats and frame rates: off while they change (re-enabled afterwards).
        setCenterStageEnabled(false)
        if session.isRunning && (cinematic || cinematicOn) { session.stopRunning() }
        session.beginConfiguration()
        session.sessionPreset = .inputPriority
        let oldInput = input
        if let oldInput { session.removeInput(oldInput) }
        guard session.canAddInput(newInput) else {
            if let oldInput, session.canAddInput(oldInput) { session.addInput(oldInput) }
            session.commitConfiguration()
            applyConnectionSettings()
            startIfNeeded()
            return result
        }
        session.addInput(newInput)
        input = newInput
        device = dev

        if !session.outputs.contains(output) {
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: frameQueue)
            if session.canAddOutput(output) { session.addOutput(output) }
        }

        if let format = Self.bestFormat(dev, mode: mode, fps: fps, cinematic: cinematic, hdr: hdrWanted,
                                        centerStage: centerStageWanted, crop: Self.ratio(for: cropIndex)),
           let duration = Self.frameDuration(format, fps: fps) {
            do {
                try dev.lockForConfiguration()
                dev.activeFormat = format
                dev.activeVideoMinFrameDuration = duration
                dev.activeVideoMaxFrameDuration = duration
                if format.supportedColorSpaces.contains(.sRGB) { dev.activeColorSpace = .sRGB }
                dev.unlockForConfiguration()
                result.ok = true
            } catch {}
        }

        // Cinematic Video is enabled on the input, and the metadata output must carry the required types.
        if cinematic && result.ok {
            // Apple: enabling reconfigures the render pipeline, so do it before the session runs.
            // The format above was picked from the Cinematic-capable ones; the result is read back below.
            newInput.isCinematicVideoCaptureEnabled = true
            if !session.outputs.contains(metadataOutput), session.canAddOutput(metadataOutput) {
                session.addOutput(metadataOutput)
            }
            metadataOutput.metadataObjectTypes = metadataOutput.requiredMetadataObjectTypesForCinematicVideoCapture
        } else if session.outputs.contains(metadataOutput) {
            session.removeOutput(metadataOutput)
        }
        session.commitConfiguration()
        applyConnectionSettings()
        result.cinematicActive = cinematic && newInput.isCinematicVideoCaptureEnabled

        // Virtual cameras that start with the ultra wide: the "1x" main camera sits at the first switch-over factor.
        baseZoom = 1
        if lens == .backWide, dev.constituentDevices.first?.deviceType == .builtInUltraWideCamera,
           let main = dev.virtualDeviceSwitchOverVideoZoomFactors.first?.doubleValue, main > 1 {
            baseZoom = CGFloat(main)
        }
        if (try? dev.lockForConfiguration()) != nil {
            dev.videoZoomFactor = clampZoom(baseZoom, dev)
            dev.unlockForConfiguration()
        }
        errorRestarts = 0
        runtimeNote = ""
        shouldRun = true
        startIfNeeded()
        applyDeviceSettings(dev)
        installHardwareControlsIfNeeded()
        DispatchQueue.main.async {
            self.previewDevice = dev
            self.updatePreviewRotation()
        }

        if result.cinematicActive {
            let f = dev.activeFormat
            if f.minSimulatedAperture > 0, f.maxSimulatedAperture >= f.minSimulatedAperture {
                result.apertureRange = f.minSimulatedAperture...f.maxSimulatedAperture
            }
        } else if cinematic {
            let list = dev.formats.filter { $0.isCinematicVideoCaptureSupported }
            let sizes = list.prefix(5).map { f -> String in
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                return "\(d.width)x\(d.height)"
            }.joined(separator: ",")
            result.diag = "\(dev.localizedName): \(list.count) Cinematic formats (\(sizes))"
        }
        return result
    }

    private func clampZoom(_ z: CGFloat, _ d: AVCaptureDevice) -> CGFloat {
        let top = min(d.maxAvailableVideoZoomFactor, d.activeFormat.videoMaxZoomFactor)
        return max(d.minAvailableVideoZoomFactor, min(z, top))
    }

    // MARK: formats

    private static func usable(_ f: AVCaptureDevice.Format, cinematic: Bool) -> Bool {
        if cinematic { return f.isCinematicVideoCaptureSupported }   // any pixel format; the data output converts to NV12
        let t = CMFormatDescriptionGetMediaSubType(f.formatDescription)
        return t == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || t == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    }

    private static func supports(_ f: AVCaptureDevice.Format, fps: Int, cinematic: Bool) -> Bool {
        let want = Double(fps)
        func fits(_ r: AVFrameRateRange) -> Bool { r.minFrameRate - 0.01 <= want && want <= r.maxFrameRate + 0.5 }
        if cinematic, let r = f.videoFrameRateRangeForCinematicVideo { return fits(r) }   // usually 30 fps only
        return f.videoSupportedFrameRateRanges.contains(where: fits)
    }

    /// The exact frame duration to set; anything outside the format's ranges raises an exception.
    private static func frameDuration(_ f: AVCaptureDevice.Format, fps: Int) -> CMTime? {
        let want = Double(fps)
        guard let r = f.videoSupportedFrameRateRanges.first(where: {
            $0.minFrameRate - 0.01 <= want && want <= $0.maxFrameRate + 0.5
        }) else { return nil }
        let d = CMTime(value: 1, timescale: CMTimeScale(fps))
        if d < r.minFrameDuration { return r.minFrameDuration }
        if d > r.maxFrameDuration { return r.maxFrameDuration }
        return d
    }

    /// Square-sensor formats (iPhone 17 front) deliver whatever shape setDynamicAspectRatio asks for; list them as 16:9.
    private static func effectiveSize(_ f: AVCaptureDevice.Format) -> (Int, Int) {
        let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        let ratios = f.supportedDynamicAspectRatios
        if ratios.contains(.ratio16x9) || ratios.contains(.ratio9x16) {
            let long = Int(max(d.width, d.height))
            return (long, (long * 9 / 16) & ~1)
        }
        return (Int(d.width), Int(d.height))
    }

    static let cropNames = ["16:9", "9:16", "1:1", "4:3", "3:4"]

    private static func ratio(for index: Int) -> AVCaptureDevice.AspectRatio {
        let all: [AVCaptureDevice.AspectRatio] = [.ratio16x9, .ratio9x16, .ratio1x1, .ratio4x3, .ratio3x4]
        return all[max(0, min(all.count - 1, index))]
    }

    private static func transposed(_ r: AVCaptureDevice.AspectRatio) -> AVCaptureDevice.AspectRatio {
        if r == .ratio16x9 { return .ratio9x16 }
        if r == .ratio9x16 { return .ratio16x9 }
        if r == .ratio4x3 { return .ratio3x4 }
        if r == .ratio3x4 { return .ratio4x3 }
        return r
    }

    private static func centerStageFits(_ f: AVCaptureDevice.Format, fps: Int) -> Bool {
        guard f.isCenterStageSupported, let r = f.videoFrameRateRangeForCenterStage else { return false }
        return r.minFrameRate - 0.5 <= Double(fps) && Double(fps) <= r.maxFrameRate + 0.5
    }

    private static func isVideoRange(_ f: AVCaptureDevice.Format) -> Bool {
        CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    private static func bestFormat(_ dev: AVCaptureDevice, mode: VideoMode, fps: Int, cinematic: Bool, hdr: Bool,
                                   centerStage: Bool, crop: AVCaptureDevice.AspectRatio) -> AVCaptureDevice.Format? {
        var list = dev.formats.filter { f in
            let s = effectiveSize(f)
            return s.0 == mode.width && s.1 == mode.height && usable(f, cinematic: cinematic)
                && supports(f, fps: fps, cinematic: cinematic)
        }
        func prefer(_ test: (AVCaptureDevice.Format) -> Bool) {
            let matching = list.filter(test)
            if !matching.isEmpty { list = matching }
        }
        // Formats that can crop to the wanted shape (square front sensor), then Center Stage / HDR if asked for.
        let other = transposed(crop)
        prefer { $0.supportedDynamicAspectRatios.contains(crop) || $0.supportedDynamicAspectRatios.contains(other) }
        if centerStage && !cinematic { prefer { centerStageFits($0, fps: fps) } }
        if hdr && !cinematic { prefer { $0.isVideoHDRSupported } }
        // Otherwise the widest field of view (avoids cropped/binned variants), 8-bit video range first.
        return list.max { a, b in
            if a.videoFieldOfView != b.videoFieldOfView { return a.videoFieldOfView < b.videoFieldOfView }
            return !isVideoRange(a) && isVideoRange(b)
        }
    }

    /// Everything this camera actually reports, so the UI never offers a mode the sensor can't do.
    static func availableModes(lens: Lens, cinematic: Bool) -> [ModeOption] {
        guard let dev = lens.device(cinematic: cinematic) else { return [] }
        var found: [VideoMode: Set<Int>] = [:]
        for f in dev.formats where usable(f, cinematic: cinematic) {
            let s = effectiveSize(f)
            guard s.1 >= 720, abs(Double(s.0) / Double(s.1) - 16.0 / 9.0) < 0.02 else { continue }
            for rate in [24, 25, 30, 60, 100, 120] where supports(f, fps: rate, cinematic: cinematic) {
                found[VideoMode(width: s.0, height: s.1), default: []].insert(rate)
            }
        }
        return found.keys.sorted { $0.width * $0.height < $1.width * $1.height }
            .map { ModeOption(mode: $0, fps: (found[$0] ?? []).sorted()) }
    }

    // MARK: picture orientation and shape

    func setStabilization(_ mode: AVCaptureVideoStabilizationMode) {
        sessionQueue.async {
            self.stabilization = mode
            self.applyConnectionSettings()
        }
    }

    /// Extra rotation (0, 90, 180, 270) on top of upright landscape, for a phone mounted another way.
    func setRotation(_ angle: CGFloat) {
        sessionQueue.async {
            self.rotation = angle
            self.applyConnectionSettings()
            if let d = self.device { self.applyCrop(d) }    // keep the chosen picture shape
        }
    }

    func setMirrored(_ on: Bool) {
        sessionQueue.async {
            self.mirrored = on
            self.applyConnectionSettings()
        }
    }

    /// Square-sensor front camera: change the picture shape by cropping the sensor, never by rotating.
    func setCrop(_ index: Int) {
        sessionQueue.async {
            self.cropIndex = index
            if let d = self.device {
                self.applyCrop(d)
                self.updateNotes(d)
            }
        }
    }

    private func applyConnectionSettings() {
        guard let c = output.connection(with: .video) else { return }
        if c !== angleConnection {              // a new connection still has its default angle
            angleConnection = c
            defaultAngle = c.videoRotationAngle
        }
        let angle = (defaultAngle + rotation).truncatingRemainder(dividingBy: 360)
        if c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
        if c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = mirrored
        }
        if c.isVideoStabilizationSupported {
            // cinematicExtended* buffers many frames (big latency): the user's choice, Off by default.
            c.preferredVideoStabilizationMode = stabilization
        }
    }

    private func applyCrop(_ dev: AVCaptureDevice, retry: Bool = false) {
        if !retry { cropRetried = false }
        cropGeneration += 1
        armCropCheck(nil)
        var want = Self.ratio(for: cropIndex)
        // The chosen name is the shape of the delivered picture, so a quarter turn swaps what the sensor must crop.
        // `ratioFlipped` covers a sensor that counts the other way; it is learned from real frames (verifyCrop).
        if (Int(rotation) % 180 != 0) != ratioFlipped { want = Self.transposed(want) }
        guard dev.activeFormat.supportedDynamicAspectRatios.contains(want) else { return }
        let expectWide: Bool? = cropIndex == 2 ? nil : (cropIndex == 0 || cropIndex == 3)
        let generation = cropGeneration
        if dev.dynamicAspectRatio == want {
            scheduleCropCheck(expectWide, generation: generation)
            return
        }
        guard (try? dev.lockForConfiguration()) != nil else { return }
        // Apple's sample keeps the device locked until the change completes.
        let unlocker = DeviceUnlocker(dev)
        dev.setDynamicAspectRatio(want) { [weak self] _, error in
            unlocker.run()
            guard let self else { return }
            let failure = error?.localizedDescription
            self.sessionQueue.async {
                if let failure { self.runtimeNote = "Crop failed: \(failure)" }
                else { self.scheduleCropCheck(expectWide, generation: generation) }
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { unlocker.run() }   // safety net
    }

    /// Looks at the picture shape a moment after a crop change, once frames with the new shape have surely arrived.
    private func scheduleCropCheck(_ wide: Bool?, generation: Int) {
        guard let wide else { return }
        sessionQueue.asyncAfter(deadline: .now() + 0.7) {
            if generation == self.cropGeneration { self.armCropCheck(wide) }
        }
    }

    private func armCropCheck(_ wide: Bool?) {
        cropLock.lock(); cropCheck = wide; cropLock.unlock()
    }

    /// If the shape did not come out as asked, use the other convention (once per change).
    private func verifyCrop(width: Int, height: Int, wide: Bool) {
        guard width != height, (width > height) != wide, !cropRetried, let d = device else { return }
        cropRetried = true
        ratioFlipped.toggle()
        UserDefaults.standard.set(ratioFlipped, forKey: "ratioFlipped")
        applyCrop(d, retry: true)
    }

    // MARK: device features

    private func currentFps(_ d: AVCaptureDevice) -> Int {
        let s = d.activeVideoMinFrameDuration.seconds
        return s > 0 ? Int((1 / s).rounded()) : 30
    }

    /// Low-light boost / Video HDR / torch / Center Stage / crop, re-applied after every (re)configuration.
    private func applyDeviceSettings(_ dev: AVCaptureDevice) {
        if (try? dev.lockForConfiguration()) != nil {
            // Auto frame rate and low-light boost both lower the frame rate in dim scenes: keep them off above 30 fps.
            if dev.activeFormat.isAutoVideoFrameRateSupported { dev.isAutoVideoFrameRateEnabled = false }
            if dev.isLowLightBoostSupported {
                dev.automaticallyEnablesLowLightBoostWhenAvailable = lowLightWanted && currentFps(dev) <= 31
            }
            if dev.activeFormat.isVideoHDRSupported {
                dev.automaticallyAdjustsVideoHDREnabled = false
                dev.isVideoHDREnabled = hdrWanted
            }
            applyTorch(dev)
            dev.unlockForConfiguration()
        }
        setCenterStageEnabled(centerStageWanted && !cinematicOn
                              && Self.centerStageFits(dev.activeFormat, fps: currentFps(dev)))
        applyCrop(dev)
        updateNotes(dev)
    }

    private func setCenterStageEnabled(_ on: Bool) {
        guard on || AVCaptureDevice.isCenterStageEnabled else { return }
        AVCaptureDevice.centerStageControlMode = .app   // the app's switch decides
        AVCaptureDevice.isCenterStageEnabled = on
    }

    private func applyTorch(_ d: AVCaptureDevice) {     // the device must be locked
        guard d.hasTorch, d.isTorchAvailable else { return }
        if torchLevel <= 0 { d.torchMode = .off; return }
        // "Max available" also works when heat has lowered the limit; a fixed 1.0 would be refused then.
        let level = torchLevel >= 0.99 ? AVCaptureDevice.maxAvailableTorchLevel : max(torchLevel, 0.01)
        try? d.setTorchModeOn(level: level)
    }

    private func updateNotes(_ dev: AVCaptureDevice) {
        var notes: [String] = []
        let f = dev.activeFormat
        if hdrWanted && !f.isVideoHDRSupported {
            notes.append("Video HDR isn't offered at this resolution/fps (try 4K30 or 1080p30)")
        }
        if centerStageWanted && (cinematicOn || !Self.centerStageFits(f, fps: currentFps(dev))) {
            notes.append("Center Stage isn't offered by this camera/mode")
        }
        if torchLevel > 0 && !dev.hasTorch { notes.append("This camera has no flash") }
        if cropIndex != 0 && f.supportedDynamicAspectRatios.isEmpty {
            notes.append("Crop \(Self.cropNames[cropIndex]) needs the iPhone 17-series front camera\(cinematicOn ? " with Cinematic off" : "")")
        }
        formatNotes = notes
    }

    private func changeSettings(_ change: @escaping () -> Void) {
        sessionQueue.async {
            change()
            if let d = self.device { self.applyDeviceSettings(d) }
        }
    }

    func setLowLightBoost(_ on: Bool) { changeSettings { self.lowLightWanted = on } }
    func setVideoHDR(_ on: Bool) { changeSettings { self.hdrWanted = on } }
    /// Front camera Center Stage (auto-framing), controlled by the app.
    func setCenterStage(_ on: Bool) { changeSettings { self.centerStageWanted = on } }

    /// Flash/torch brightness, 0...1 (0 = off).
    func setTorchLevel(_ level: Float) {
        sessionQueue.async {
            self.torchLevel = level
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            self.applyTorch(d)
            d.unlockForConfiguration()
            self.updateNotes(d)
        }
    }

    // MARK: status

    func readStatus(_ done: @escaping (Status) -> Void) {
        sessionQueue.async {
            var s = Status()
            if let d = self.device {
                s.hdr = d.isVideoHDREnabled
                s.lowLight = d.isLowLightBoostEnabled
                s.zoomLow = Double(d.minAvailableVideoZoomFactor / self.baseZoom)
                let top = min(d.maxAvailableVideoZoomFactor, d.activeFormat.videoMaxZoomFactor, 10 * self.baseZoom)
                s.zoomHigh = max(s.zoomLow + 0.1, Double(top / self.baseZoom))
            }
            s.stabilization = self.activeStabilizationName()
            s.note = (self.formatNotes + [self.runtimeNote]).filter { !$0.isEmpty }.joined(separator: "; ")
            DispatchQueue.main.async { done(s) }
        }
    }

    private func activeStabilizationName() -> String {
        guard let c = output.connection(with: .video) else { return "-" }
        switch c.activeVideoStabilizationMode {
        case .off: return "Off"
        case .standard: return "Standard"
        case .lowLatency: return "Low Latency"
        case .cinematic: return "Cinematic"
        case .cinematicExtended: return "Cinematic Extended"
        case .cinematicExtendedEnhanced: return "Cinematic Extended Enhanced"
        case .previewOptimized: return "Preview Optimized"
        default: return "Auto"
        }
    }

    // MARK: manual controls

    private func withDevice(_ body: @escaping (AVCaptureDevice) -> Void) {
        sessionQueue.async {
            guard let d = self.device else { return }
            do { try d.lockForConfiguration(); body(d); d.unlockForConfiguration() } catch {}
        }
    }

    /// `factor` is in UI terms (1.0 = main camera, 0.5 = ultra wide on virtual devices). Works with Cinematic too.
    func setZoom(_ factor: CGFloat) {
        withDevice { d in d.videoZoomFactor = self.clampZoom(min(factor, 10) * self.baseZoom, d) }
    }

    func setLockExposure(_ on: Bool) {
        withDevice { d in
            if on { if d.isExposureModeSupported(.locked) { d.exposureMode = .locked } }
            else if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
        }
    }

    func setLockFocus(_ on: Bool) {
        withDevice { d in
            if self.cinematicOn {   // Cinematic: hold focus on the last tapped point instead of changing the focus mode
                if on { d.setCinematicVideoFixedFocus(at: self.lastFocusPoint, focusMode: .strong) }
                else { d.setCinematicVideoTrackingFocus(at: self.lastFocusPoint, focusMode: .strong) }
                return
            }
            if on { if d.isFocusModeSupported(.locked) { d.focusMode = .locked } }
            else if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
        }
    }

    /// Tap to focus and expose. `point` is in device (point-of-interest) coordinates. In Cinematic it racks focus.
    func focus(at point: CGPoint, lock: Bool) {
        let p = CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
        withDevice { d in
            self.lastFocusPoint = p
            if self.cinematicOn {
                if lock { d.setCinematicVideoFixedFocus(at: p, focusMode: .strong) }
                else { d.setCinematicVideoTrackingFocus(at: p, focusMode: .strong) }
                return
            }
            if d.isFocusPointOfInterestSupported {
                d.focusPointOfInterest = p
                let mode: AVCaptureDevice.FocusMode = lock ? .autoFocus : .continuousAutoFocus
                if d.isFocusModeSupported(mode) { d.focusMode = mode }
            }
            if d.isExposurePointOfInterestSupported && d.exposureMode == .continuousAutoExposure {
                d.exposurePointOfInterest = p
                d.exposureMode = .continuousAutoExposure
            }
        }
    }

    /// Tap on the delivered picture (0...1, as the PC shows it). The output knows its own rotation, mirroring and crop.
    func focus(atPicturePoint p: CGPoint, lock: Bool) {
        sessionQueue.async {
            let frame = self.output.outputRectConverted(fromMetadataOutputRect: CGRect(x: 0, y: 0, width: 1, height: 1))
            guard frame.width > 0, frame.height > 0 else { return }
            let spot = CGRect(x: frame.minX + p.x * frame.width, y: frame.minY + p.y * frame.height,
                              width: frame.width * 0.001, height: frame.height * 0.001)
            let r = self.output.metadataOutputRectConverted(fromOutputRect: spot)
            self.focus(at: CGPoint(x: r.midX, y: r.midY), lock: lock)
        }
    }

    func setAutoExposure() {
        withDevice { d in if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure } }
    }

    func setManualExposure(iso: Float, shutterDenominator: Double) {
        withDevice { d in
            guard d.isExposureModeSupported(.custom) else {
                self.runtimeNote = "Manual exposure isn't offered by this camera/mode"
                return
            }
            let f = d.activeFormat
            var duration = CMTime(seconds: 1 / max(1, shutterDenominator), preferredTimescale: 1_000_000)
            let frame = d.activeVideoMaxFrameDuration
            if frame.isValid && duration > frame { duration = frame }   // a longer shutter would drop the frame rate
            if duration < f.minExposureDuration { duration = f.minExposureDuration }
            if duration > f.maxExposureDuration { duration = f.maxExposureDuration }
            d.setExposureModeCustom(duration: duration, iso: max(f.minISO, min(iso, f.maxISO)), completionHandler: nil)
            self.sessionQueue.asyncAfter(deadline: .now() + 0.5) {
                self.runtimeNote = d.exposureMode == .custom ? "" : "This mode ignored manual ISO/shutter (the camera keeps auto exposure)"
            }
        }
    }

    func setExposureBias(_ ev: Float) {
        withDevice { d in d.setExposureTargetBias(max(d.minExposureTargetBias, min(ev, d.maxExposureTargetBias)), completionHandler: nil) }
    }

    func setAutoFocus() {
        withDevice { d in if !self.cinematicOn, d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus } }
    }

    func setManualFocus(_ position: Float) {
        withDevice { d in
            if self.cinematicOn {
                self.runtimeNote = "Manual focus isn't available in Cinematic (Apple drives focus): tap the picture to rack focus, or use Lock focus"
                return
            }
            if d.isLockingFocusWithCustomLensPositionSupported {
                d.setFocusModeLocked(lensPosition: max(0, min(1, position)), completionHandler: nil)
            }
        }
    }

    func setAutoWhiteBalance() {
        withDevice { d in if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance } }
    }

    func setManualWhiteBalance(kelvin: Float) {
        withDevice { d in
            guard d.isLockingWhiteBalanceWithCustomDeviceGainsSupported else { return }
            let tt = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: kelvin, tint: 0)
            var g = d.deviceWhiteBalanceGains(for: tt)
            let m = d.maxWhiteBalanceGain
            g.redGain = max(1, min(g.redGain, m))
            g.greenGain = max(1, min(g.greenGain, m))
            g.blueGain = max(1, min(g.blueGain, m))
            d.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
        }
    }

    /// Cinematic "f-number" (simulated aperture): smaller = stronger bokeh.
    func setSimulatedAperture(_ f: Float) {
        sessionQueue.async {
            guard let i = self.input, i.isCinematicVideoCaptureEnabled else { return }
            let format = i.device.activeFormat
            guard format.minSimulatedAperture > 0, format.maxSimulatedAperture >= format.minSimulatedAperture else { return }
            i.simulatedAperture = max(format.minSimulatedAperture, min(f, format.maxSimulatedAperture))
        }
    }

    // MARK: Camera Control (iPhone 16/17 hardware button)

    private func installHardwareControlsIfNeeded() {
        guard !controlsInstalled, session.supportsControls else { return }
        controlsInstalled = true
        session.setControlsDelegate(self, queue: DispatchQueue.main)
        let zoom = AVCaptureSlider("Zoom", symbolName: "plus.magnifyingglass", in: 1...10, step: 0.1)
        zoom.value = 1
        zoom.setActionQueue(DispatchQueue.main) { [weak self] v in self?.onHardwareZoom?(Double(v)) }
        let aperture = AVCaptureSlider("Aperture", symbolName: "camera.aperture", in: 1.4...16, step: 0.1)
        aperture.value = 2.8
        aperture.setActionQueue(DispatchQueue.main) { [weak self] v in self?.onHardwareAperture?(Double(v)) }
        session.beginConfiguration()
        for c in [zoom, aperture] where session.canAddControl(c) { session.addControl(c) }
        session.commitConfiguration()
    }

    func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {}
    func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {}

    // MARK: preview (main thread)

    /// Keeps the on-phone preview upright in every interface orientation.
    func attachPreview(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        updatePreviewRotation()
    }

    private func updatePreviewRotation() {
        previewObservation = nil
        previewCoordinator = nil
        guard let layer = previewLayer, let dev = previewDevice else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: dev, previewLayer: layer)
        previewCoordinator = coordinator
        previewObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak layer] c, _ in
            let angle = c.videoRotationAngleForHorizonLevelPreview
            let target = layer
            DispatchQueue.main.async {
                if let connection = target?.connection, connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                }
            }
        }
    }

    // MARK: delegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        cropLock.lock()
        let expectWide = cropCheck
        cropCheck = nil
        cropLock.unlock()
        if let wide = expectWide {
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
            sessionQueue.async { self.verifyCrop(width: w, height: h, wide: wide) }
        }
        onFrame?(pb, pts)
    }
}
