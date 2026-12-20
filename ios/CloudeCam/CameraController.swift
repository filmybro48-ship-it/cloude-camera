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
    var device: AVCaptureDevice? { device(cinematic: false) }
}

struct VideoMode: Hashable, Identifiable {
    let width: Int
    let height: Int
    var id: String { "\(width)x\(height)" }
    var label: String { height >= 2160 ? "4K" : "\(height)p" }
}

struct ModeOption: Hashable {
    let mode: VideoMode
    let fps: [Int]
}

/// Owns the AVCaptureSession. Frames are NV12 (video range) and delivered on `frameQueue`.
final class CameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                              AVCaptureSessionControlsDelegate {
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
    private(set) var device: AVCaptureDevice?
    private var controlsInstalled = false
    private var stabilization: AVCaptureVideoStabilizationMode = .off
    /// Device zoom factor that corresponds to "1x" in the UI (the main camera sits at the first switch-over on virtual devices).
    private var baseZoom: CGFloat = 1
    private(set) var activeStabName = "-"
    private var rotation: CGFloat = 0
    private var autoRot: CGFloat = 0
    private var lastBufW = 0, lastBufH = 0
    private var lowLightWanted = true, hdrWanted = false, centerStageWanted = false
    private var torchLevel: Float = 0
    /// Human-readable note about requested features the current camera/format can't do.
    private var baseNote = ""
    private var runtimeNote = ""
    var unsupportedNote: String { [baseNote, runtimeNote].filter { !$0.isEmpty }.joined(separator: "; ") }
    /// Cinematic Video is on: Apple forbids changing the focus mode (NSInvalidArgumentException) and drives focus itself.
    private var cinematicOn: Bool { input?.isCinematicVideoCaptureEnabled ?? false }
    private var lastFocusPoint = CGPoint(x: 0.5, y: 0.5)
    var hdrActive: Bool { device?.isVideoHDREnabled ?? false }
    var lowLightActive: Bool { device?.isLowLightBoostEnabled ?? false }

    func requestAccess(_ done: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { ok in DispatchQueue.main.async { done(ok) } }
    }

    struct Result {
        var ok: Bool
        var cinematicActive: Bool
        var apertureRange: ClosedRange<Float>?
        var apertureDefault: Float?
        var diag = ""
    }

    func configure(lens: Lens, cinematic: Bool, mode: VideoMode, fps: Int, hdr: Bool,
                   mirrored: Bool, completion: @escaping (Result) -> Void) {
        sessionQueue.async {
            func finish(_ r: Result) { DispatchQueue.main.async { completion(r) } }
            guard let dev = lens.device(cinematic: cinematic),
                  let newInput = try? AVCaptureDeviceInput(device: dev) else {
                finish(Result(ok: false, cinematicActive: false)); return
            }
            let wasCinematic = self.input?.isCinematicVideoCaptureEnabled ?? false
            if self.session.isRunning && (cinematic || wasCinematic) { self.session.stopRunning() }
            self.session.beginConfiguration()
            self.session.sessionPreset = .inputPriority
            if let old = self.input { self.session.removeInput(old) }
            guard self.session.canAddInput(newInput) else {
                self.session.commitConfiguration()
                finish(Result(ok: false, cinematicActive: false)); return
            }
            self.session.addInput(newInput)
            self.input = newInput
            self.device = dev

            if !self.session.outputs.contains(self.output) {
                self.output.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                ]
                self.output.alwaysDiscardsLateVideoFrames = true
                self.output.setSampleBufferDelegate(self, queue: self.frameQueue)
                if self.session.canAddOutput(self.output) { self.session.addOutput(self.output) }
            }

            if cinematic && lens == .front {   // Center Stage crops the sensor and can hide Cinematic formats
                AVCaptureDevice.centerStageControlMode = .cooperative
                AVCaptureDevice.isCenterStageEnabled = false
            }
            var ok = false
            if let fmt = Self.bestFormat(dev, mode: mode, fps: fps, cinematic: cinematic, preferHDR: hdr, ratio: Self.ratio(for: self.cropIndex)) {
                do {
                    try dev.lockForConfiguration()
                    dev.activeFormat = fmt
                    let d = CMTime(value: 1, timescale: CMTimeScale(fps))
                    dev.activeVideoMinFrameDuration = d
                    dev.activeVideoMaxFrameDuration = d
                    if dev.activeFormat.supportedColorSpaces.contains(.sRGB) { dev.activeColorSpace = .sRGB }
                    dev.unlockForConfiguration()
                    ok = true
                } catch {}
            }

            // Cinematic Video: enabled on the input, and the metadata output must carry the required types.
            var cinematicActive = false
            if cinematic, ok {
                // Apple: enabling reconfigures the render pipeline, so do it before the session starts running.
                // Don't gate on isCinematicVideoCaptureSupported (it can read false mid-configuration); read back after.
                newInput.isCinematicVideoCaptureEnabled = true
                if !self.session.outputs.contains(self.metadataOutput), self.session.canAddOutput(self.metadataOutput) {
                    self.session.addOutput(self.metadataOutput)
                }
                self.metadataOutput.metadataObjectTypes = self.metadataOutput.requiredMetadataObjectTypesForCinematicVideoCapture
                cinematicActive = newInput.isCinematicVideoCaptureEnabled
            } else if self.session.outputs.contains(self.metadataOutput) {
                self.session.removeOutput(self.metadataOutput)
            }

            if let conn = self.output.connection(with: .video) {
                let angle = (self.rotation + self.autoRot).truncatingRemainder(dividingBy: 360)
                if conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle }
                if conn.isVideoMirroringSupported {
                    conn.automaticallyAdjustsVideoMirroring = false
                    conn.isVideoMirrored = mirrored
                }
                if conn.isVideoStabilizationSupported {
                    // cinematicExtended* buffers many frames (big latency) - use the user's choice (default: standard).
                    conn.preferredVideoStabilizationMode = self.stabilization
                }
            }
            self.session.commitConfiguration()
            cinematicActive = cinematicActive && newInput.isCinematicVideoCaptureEnabled
            self.baseZoom = 1
            if lens == .backWide, let main = dev.virtualDeviceSwitchOverVideoZoomFactors.first?.doubleValue, main > 1 {
                // Dual Wide / Triple: factor 1.0 is the ultra-wide; the 1x "main" camera sits at the first switch-over factor.
                self.baseZoom = CGFloat(main)
            }
            if (try? dev.lockForConfiguration()) != nil { dev.videoZoomFactor = self.baseZoom; dev.unlockForConfiguration() }
            self.refreshStabName()
            if !self.session.isRunning { self.session.startRunning() }
            self.applyOrientation(dev)
            self.applyDeviceSettings(dev, cinematic: cinematic)
            self.installHardwareControlsIfNeeded()

            var range: ClosedRange<Float>?
            var def: Float?
            if cinematicActive {
                let f = dev.activeFormat
                if f.minSimulatedAperture > 0, f.maxSimulatedAperture >= f.minSimulatedAperture {
                    range = f.minSimulatedAperture...f.maxSimulatedAperture
                    def = f.defaultSimulatedAperture
                    newInput.simulatedAperture = f.defaultSimulatedAperture
                }
            }
            var diag = ""
            if cinematic && !cinematicActive {
                let n = dev.formats.filter { $0.isCinematicVideoCaptureSupported }.count
                let list = dev.formats.filter { $0.isCinematicVideoCaptureSupported }.prefix(5).map { f -> String in
                    let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                    return "\(d.width)x\(d.height)" }.joined(separator: ",")
                diag = "\(dev.localizedName) [\(dev.deviceType.rawValue.replacingOccurrences(of: "AVCaptureDeviceType", with: ""))]: \(n) Cinematic formats (\(list)), active format supports=\(dev.activeFormat.isCinematicVideoCaptureSupported) \(CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription).width)w"
            }
            finish(Result(ok: ok, cinematicActive: cinematicActive, apertureRange: range, apertureDefault: def, diag: diag))
        }
    }

    func stop() { sessionQueue.async { self.session.stopRunning() } }

    // MARK: formats

    /// Cinematic formats are often 10-bit HDR (x420); the capture output converts them to 8-bit NV12 for us.
    private static func usable(_ f: AVCaptureDevice.Format, cinematic: Bool) -> Bool {
        if cinematic { return f.isCinematicVideoCaptureSupported }   // any pixel format; the data output converts to NV12
        let t = CMFormatDescriptionGetMediaSubType(f.formatDescription)
        if t == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || t == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange { return true }
        return cinematic && (t == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || t == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
    }

    /// Square-sensor formats (iPhone 17 front) output the aspect ratio set with setDynamicAspectRatio; we always ask for 16:9.
    static func supports16x9(_ f: AVCaptureDevice.Format) -> Bool { f.supportedDynamicAspectRatios.contains(.ratio16x9) }

    static func effectiveSize(_ f: AVCaptureDevice.Format) -> (Int, Int) {
        let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        if supports16x9(f) { return (Int(d.width), (Int(d.width) * 9 / 16) & ~1) }
        return (Int(d.width), Int(d.height))
    }

    static func ratio(for index: Int) -> AVCaptureDevice.AspectRatio {
        let all: [AVCaptureDevice.AspectRatio] = [.ratio16x9, .ratio9x16, .ratio1x1, .ratio4x3, .ratio3x4]
        return all[max(0, min(all.count - 1, index))]
    }

    static func bestFormat(_ dev: AVCaptureDevice, mode: VideoMode, fps: Int, cinematic: Bool, preferHDR: Bool = false, ratio: AVCaptureDevice.AspectRatio? = nil) -> AVCaptureDevice.Format? {
        let candidates = dev.formats.filter { f in
            let d = effectiveSize(f)
            return d.0 == mode.width && d.1 == mode.height && usable(f, cinematic: cinematic)
                && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(fps) }
                && (!cinematic || f.isCinematicVideoCaptureSupported)
        }
        // Video HDR needs a format that supports it; otherwise widest field of view first (avoids cropped/binned variants).
        // Front camera: prefer a format that can actually crop to the wanted ratio (square Center Stage formats).
        var cands = candidates
        if let ratio, cands.contains(where: { $0.supportedDynamicAspectRatios.contains(ratio) }) {
            cands = cands.filter { $0.supportedDynamicAspectRatios.contains(ratio) }
        }
        let pool = (preferHDR && !cinematic) ? (cands.filter { $0.isVideoHDRSupported }.isEmpty ? cands : cands.filter { $0.isVideoHDRSupported }) : cands
        return pool.max { $0.videoFieldOfView < $1.videoFieldOfView }
    }

    /// Everything this device actually reports, so the UI never offers a mode the sensor can't do.
    static func availableModes(lens: Lens, cinematic: Bool) -> [ModeOption] {
        guard let dev = lens.device(cinematic: cinematic) else { return [] }
        var best: [VideoMode: Double] = [:]
        for f in dev.formats where usable(f, cinematic: cinematic) {
            if cinematic && !f.isCinematicVideoCaptureSupported { continue }
            let d = effectiveSize(f)
            guard d.1 >= 720, abs(Double(d.0) / Double(d.1) - 16.0 / 9.0) < 0.02 else { continue }
            let m = VideoMode(width: d.0, height: d.1)
            let maxFps = f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            best[m] = max(best[m] ?? 0, maxFps)
        }
        return best.keys.sorted { $0.height < $1.height }.map { m in
            let maxFps = best[m] ?? 30
            let opts = [24, 25, 30, 60, 100, 120].filter { Double($0) <= maxFps + 0.5 }
            return ModeOption(mode: m, fps: opts.isEmpty ? [30] : opts)
        }
    }

    // MARK: native-camera extras

    func setStabilization(_ mode: AVCaptureVideoStabilizationMode) {
        sessionQueue.async {
            self.stabilization = mode
            if let conn = self.output.connection(with: .video), conn.isVideoStabilizationSupported {
                conn.preferredVideoStabilizationMode = mode
            }
            self.refreshStabName()
        }
    }

    private func refreshStabName() {
        guard let conn = output.connection(with: .video) else { return }
        switch conn.activeVideoStabilizationMode {
        case .off: activeStabName = "Off"
        case .standard: activeStabName = "Standard"
        case .lowLatency: activeStabName = "Low Latency"
        case .cinematic: activeStabName = "Cinematic"
        case .cinematicExtended: activeStabName = "Cinematic Extended"
        case .cinematicExtendedEnhanced: activeStabName = "Cinematic Extended Enhanced"
        case .previewOptimized: activeStabName = "Preview Optimized"
        default: activeStabName = "Auto"
        }
    }

    /// Rotates the output picture (0, 90, 180, 270) - what you'd get turning the phone.
    func setRotation(_ angle: CGFloat) {
        sessionQueue.async {
            self.rotation = angle; self.autoRot = 0
            if let d = self.device { self.applyOrientation(d) }
        }
    }

    private func applyOrientation(_ dev: AVCaptureDevice) {
        let a = (rotation + autoRot).truncatingRemainder(dividingBy: 360)
        if let conn = output.connection(with: .video), conn.isVideoRotationAngleSupported(a) { conn.videoRotationAngle = a }
    }

    static let cropNames = ["16:9", "9:16", "1:1", "4:3", "3:4"]
    private var cropIndex = 0

    /// Center Stage front camera (square sensor): crop the sensor to a different aspect ratio. No rotation involved.
    func setCrop(_ index: Int) {
        sessionQueue.async {
            self.cropIndex = index; self.autoRot = 0
            if let d = self.device { self.applyCrop(d) }
        }
    }

    /// Returns false when the active format has no dynamic aspect ratio (only square-sensor front formats do).
    /// Apple's sample keeps the device locked until setDynamicAspectRatio completes, so the lock is released in the completion handler.
    @discardableResult
    private func applyCrop(_ dev: AVCaptureDevice) -> Bool {
        let all: [AVCaptureDevice.AspectRatio] = [.ratio16x9, .ratio9x16, .ratio1x1, .ratio4x3, .ratio3x4]
        let want = all[max(0, min(all.count - 1, cropIndex))]
        let f = dev.activeFormat
        guard f.supportedDynamicAspectRatios.contains(want) else { return false }
        if dev.dynamicAspectRatio == want { fixCropRotation(); return true }
        guard (try? dev.lockForConfiguration()) != nil else { return false }
        let gate = NSLock(); var released = false
        func release() { gate.lock(); defer { gate.unlock() }; if !released { released = true; dev.unlockForConfiguration() } }
        dev.setDynamicAspectRatio(want) { [weak self] _, err in
            release()
            self?.runtimeNote = err == nil ? "" : "Crop failed: \(err!.localizedDescription)"
            self?.sessionQueue.asyncAfter(deadline: .now() + 0.8) {
                guard let self, err == nil else { return }
                let d = CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription)
                self.runtimeNote = "Crop \(Self.cropNames[self.cropIndex]): sensor format \(d.width)x\(d.height), camera ratio \(dev.dynamicAspectRatio.map { "\($0)" } ?? "none"), picture \(self.lastBufW)x\(self.lastBufH)"
            }
            self?.sessionQueue.asyncAfter(deadline: .now() + 0.5) { self?.fixCropRotation() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { release() }   // safety net
        return true
    }

    /// The sensor is mounted portrait: depending on how the buffer comes out, a 16:9 crop can arrive as a tall picture.
    /// If the delivered picture's orientation is opposite to the crop that was asked for, turn it 90 degrees (only while the user's own Rotate is 0).
    private func fixCropRotation() {
        guard let dev = device, dev.activeFormat.supportedDynamicAspectRatios.count > 0, rotation == 0 else { autoRot = 0; return }
        let portraitWanted = (cropIndex == 1 || cropIndex == 4)
        let squareWanted = (cropIndex == 2)
        guard !squareWanted, lastBufW > 0, lastBufH > 0 else { return }
        let portraitNow = lastBufH > lastBufW
        if portraitNow != portraitWanted {
            autoRot = autoRot == 0 ? 90 : 0
            applyOrientation(dev)
        }
    }

    /// Re-applies Low-light boost / Video HDR / Center Stage / torch after every (re)configuration and records what's unsupported.
    private func applyDeviceSettings(_ dev: AVCaptureDevice, cinematic: Bool) {
        var notes: [String] = []
        if (try? dev.lockForConfiguration()) != nil {
            // Low-light boost and auto frame rate both lower the frame rate in dim scenes: keep them off above 30 fps.
            let fpsNow = dev.activeVideoMinFrameDuration.seconds > 0 ? 1 / dev.activeVideoMinFrameDuration.seconds : 30
            if dev.activeFormat.isAutoVideoFrameRateSupported { dev.isAutoVideoFrameRateEnabled = false }
            if dev.isLowLightBoostSupported { dev.automaticallyEnablesLowLightBoostWhenAvailable = lowLightWanted && fpsNow <= 31 }
            if lowLightWanted && fpsNow > 31 { notes.append("Low-light boost is off above 30 fps (it would lower the frame rate)") }
            else if !dev.isLowLightBoostSupported && lowLightWanted { notes.append("Low-light boost isn't offered by this camera/mode (needs ~30 fps or less)") }
            if dev.activeFormat.isVideoHDRSupported {
                dev.automaticallyAdjustsVideoHDREnabled = false
                dev.isVideoHDREnabled = hdrWanted
            } else if hdrWanted { notes.append("Video HDR isn't offered at this resolution/fps (try 4K30 or 1080p30)") }
            if dev.hasTorch && dev.isTorchAvailable {
                if torchLevel <= 0 { dev.torchMode = .off }
                else { try? dev.setTorchModeOn(level: min(max(torchLevel, 0.01), AVCaptureDevice.maxAvailableTorchLevel)) }
            }
            dev.unlockForConfiguration()
        }
        if centerStageWanted {
            if dev.activeFormat.isCenterStageSupported && !cinematic {
                AVCaptureDevice.centerStageControlMode = .app
                AVCaptureDevice.isCenterStageEnabled = true
            } else { notes.append("Center Stage isn't offered by this camera/mode") }
        } else if dev.activeFormat.isCenterStageSupported && AVCaptureDevice.isCenterStageEnabled {
            AVCaptureDevice.centerStageControlMode = .app
            AVCaptureDevice.isCenterStageEnabled = false
        }
        if cropIndex != 0 && !applyCrop(dev) { notes.append(cinematic ? "Crop \(Self.cropNames[cropIndex]) isn't offered for this Cinematic format - turn Cinematic off to crop" : "Crop \(Self.cropNames[cropIndex]) needs the iPhone 17-series front camera (Center Stage, square sensor)") }
        else if cropIndex == 0 { applyCrop(dev) }
        baseNote = notes.joined(separator: "; ")
    }

    func setLowLightBoost(_ on: Bool) { sessionQueue.async { self.lowLightWanted = on; if let d = self.device { self.applyDeviceSettings(d, cinematic: self.input?.isCinematicVideoCaptureEnabled ?? false) } } }
    func setVideoHDR(_ on: Bool) { sessionQueue.async { self.hdrWanted = on; if let d = self.device { self.applyDeviceSettings(d, cinematic: self.input?.isCinematicVideoCaptureEnabled ?? false) } } }
    /// Front camera Center Stage (auto-framing), controlled by the app.
    func setCenterStage(_ on: Bool) { sessionQueue.async { self.centerStageWanted = on; if let d = self.device { self.applyDeviceSettings(d, cinematic: self.input?.isCinematicVideoCaptureEnabled ?? false) } } }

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

    // MARK: manual controls

    private func withDevice(_ body: @escaping (AVCaptureDevice) -> Void) {
        sessionQueue.async {
            guard let d = self.device else { return }
            do { try d.lockForConfiguration(); body(d); d.unlockForConfiguration() } catch {}
        }
    }

    /// `factor` is in UI terms (1.0 = main camera, 0.5 = ultra-wide on virtual devices). Works in normal and Cinematic modes.
    func setZoom(_ factor: CGFloat) {
        withDevice { d in
            let target = factor * self.baseZoom
            let maxZ = min(d.maxAvailableVideoZoomFactor, d.activeFormat.videoMaxZoomFactor, 10 * self.baseZoom)
            d.videoZoomFactor = max(d.minAvailableVideoZoomFactor, min(target, maxZ))
        }
    }

    /// Smallest and largest UI zoom this camera/format allows.
    var zoomRange: ClosedRange<Double> {
        guard let d = device else { return 1...10 }
        let lo = Double(d.minAvailableVideoZoomFactor / baseZoom)
        let hi = Double(min(d.maxAvailableVideoZoomFactor, d.activeFormat.videoMaxZoomFactor, 10 * baseZoom) / baseZoom)
        return lo...max(lo + 0.1, hi)
    }

    /// Flash/torch brightness, 0...1 (0 = off).
    func setTorchLevel(_ level: Float) {
        sessionQueue.async {
            self.torchLevel = level
            guard let d = self.device, d.hasTorch, d.isTorchAvailable else { return }
            if (try? d.lockForConfiguration()) != nil {
                if level <= 0 { d.torchMode = .off }
                else { try? d.setTorchModeOn(level: min(max(level, 0.01), AVCaptureDevice.maxAvailableTorchLevel)) }
                d.unlockForConfiguration()
            }
        }
    }

    /// Cinematic "f-number" (simulated aperture): smaller = stronger bokeh.
    func setSimulatedAperture(_ f: Float) {
        sessionQueue.async {
            guard let i = self.input, i.isCinematicVideoCaptureEnabled else { return }
            let fmt = i.device.activeFormat
            i.simulatedAperture = max(fmt.minSimulatedAperture, min(f, fmt.maxSimulatedAperture))
        }
    }

    /// Tap-to-focus. In Cinematic mode this drives the rack-focus tracker; otherwise normal focus/exposure point.
    func focus(at point: CGPoint, cinematic: Bool) {
        lastFocusPoint = point
        withDevice { d in
            if cinematic {
                d.setCinematicVideoTrackingFocus(at: point, focusMode: .strong)
            } else {
                if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = point }
                if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            }
        }
    }

    func setAutoExposure() {
        withDevice { d in if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure } }
    }

    func setManualExposure(iso: Float, shutterDenominator: Double) {
        withDevice { d in
            let f = d.activeFormat
            let clampedISO = max(f.minISO, min(iso, f.maxISO))
            var dur = CMTime(value: 1, timescale: CMTimeScale(max(1, shutterDenominator)))
            if dur < f.minExposureDuration { dur = f.minExposureDuration }
            if dur > f.maxExposureDuration { dur = f.maxExposureDuration }
            guard d.isExposureModeSupported(.custom) else { self.runtimeNote = "Manual exposure isn't offered by this camera/mode"; return }
            d.setExposureModeCustom(duration: dur, iso: clampedISO, completionHandler: nil)
            self.sessionQueue.asyncAfter(deadline: .now() + 0.5) {
                self.runtimeNote = (d.exposureMode == .custom) ? "" : "This mode ignored manual ISO/shutter (the camera keeps auto exposure)"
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
            if self.cinematicOn { self.runtimeNote = "Manual focus isn't available in Cinematic (Apple drives focus): tap the picture to rack focus, or use Lock focus"; return }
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

    // MARK: Camera Control (iPhone 16/17 hardware button)

    private func installHardwareControlsIfNeeded() {
        guard !controlsInstalled else { return }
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

    // MARK: delegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastBufW = CVPixelBufferGetWidth(pb); lastBufH = CVPixelBufferGetHeight(pb)
        onFrame?(pb, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }
}
