import CoreImage
import CoreImage.CIFilterBuiltins
import Vision
import UIKit
import Metal

enum BackgroundMode: String, CaseIterable, Identifiable {
    case none = "Off"
    case blur = "Blur"
    case replace = "Replace"
    case chroma = "Green key"
    var id: String { rawValue }
}

struct EffectSettings {
    var background: BackgroundMode = .none
    var blurRadius: Double = 18
    var replacementImage: CIImage?
    var lut: LUTData?
    var lutIntensity: Double = 1.0
    var brightness: Double = 0
    var saturation: Double = 1
    var contrast: Double = 1
    var sharpness: Double = 0
}

struct LUTData {
    let size: Int
    let data: Data   // RGBA float32
}

/// Person segmentation + compositing + colour grading. Runs on the capture queue.
final class EffectsProcessor {
    private let context: CIContext
    private let seqHandler = VNSequenceRequestHandler()
    private let segRequest: VNGeneratePersonSegmentationRequest
    private var lastMask: CIImage?
    private var frameIndex = 0
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)
    private var chromaCube: Data?

    var settings = EffectSettings()
    private let settingsLock = NSLock()

    init() {
        if let dev = MTLCreateSystemDefaultDevice() {
            context = CIContext(mtlDevice: dev, options: [.cacheIntermediates: false])
        } else {
            context = CIContext()
        }
        segRequest = VNGeneratePersonSegmentationRequest()
        segRequest.qualityLevel = .fast
        segRequest.outputPixelFormat = kCVPixelFormatType_OneComponent8
    }

    func update(_ block: (inout EffectSettings) -> Void) {
        settingsLock.lock(); block(&settings); settingsLock.unlock()
    }

    private func snapshot() -> EffectSettings {
        settingsLock.lock(); defer { settingsLock.unlock() }
        return settings
    }

    /// Returns the input buffer untouched when no effect is active.
    func process(_ input: CVPixelBuffer, fps: Int) -> CVPixelBuffer {
        let s = snapshot()
        let needsGrade = s.lut != nil || s.brightness != 0 || s.saturation != 1 || s.contrast != 1 || s.sharpness != 0
        if s.background == .none && !needsGrade { return input }

        var image = CIImage(cvPixelBuffer: input)
        let extent = image.extent

        if s.background == .chroma {       // colour keying needs no person detection
            image = chromaKey(image).composited(over: backdrop(s, extent: extent)).cropped(to: extent)
        } else if s.background != .none {
            frameIndex += 1
            let stride = fps > 60 ? 4 : (fps > 30 ? 3 : 2)   // segmentation is the heaviest effect: run it less often at high fps
            if lastMask == nil || lastMask?.extent != extent || frameIndex % stride == 0 {
                lastMask = personMask(for: input, extent: extent)
            }
            if let mask = lastMask {
                image = composite(image, mask: mask, settings: s, extent: extent)
            }
        }

        if let lut = s.lut {
            let f = CIFilter.colorCubeWithColorSpace()
            f.inputImage = image
            f.cubeDimension = Float(lut.size)
            f.cubeData = lut.data
            f.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
            if let graded = f.outputImage {
                image = s.lutIntensity >= 0.99 ? graded : blend(image, graded, amount: s.lutIntensity)
            }
        }
        if s.brightness != 0 || s.saturation != 1 || s.contrast != 1 {
            let c = CIFilter.colorControls()
            c.inputImage = image
            c.brightness = Float(s.brightness)
            c.saturation = Float(s.saturation)
            c.contrast = Float(s.contrast)
            image = c.outputImage ?? image
        }
        if s.sharpness > 0 {
            let sh = CIFilter.sharpenLuminance()
            sh.inputImage = image
            sh.sharpness = Float(s.sharpness)
            image = sh.outputImage ?? image
        }

        guard let dst = makeBuffer(width: CVPixelBufferGetWidth(input), height: CVPixelBufferGetHeight(input)) else { return input }
        CVBufferPropagateAttachments(input, dst)   // same colour matrix as the camera, so colours don't shift
        context.render(image, to: dst)
        return dst
    }

    // MARK: segmentation

    private func personMask(for pb: CVPixelBuffer, extent: CGRect) -> CIImage? {
        do {
            try seqHandler.perform([segRequest], on: pb)
            guard let m = segRequest.results?.first?.pixelBuffer else { return nil }
            var mask = CIImage(cvPixelBuffer: m)
            mask = mask.transformed(by: CGAffineTransform(scaleX: extent.width / mask.extent.width,
                                                          y: extent.height / mask.extent.height))
            // slight feather for softer edges
            return mask.clampedToExtent().applyingGaussianBlur(sigma: 2).cropped(to: extent)
        } catch {
            return nil
        }
    }

    private func composite(_ image: CIImage, mask: CIImage, settings s: EffectSettings, extent: CGRect) -> CIImage {
        switch s.background {
        case .none, .chroma:
            return image
        case .blur:
            let bg = image.clampedToExtent().applyingGaussianBlur(sigma: s.blurRadius).cropped(to: extent)
            return blendWithMask(foreground: image, background: bg, mask: mask)
        case .replace:
            return blendWithMask(foreground: image, background: backdrop(s, extent: extent), mask: mask)
        }
    }

    private func backdrop(_ s: EffectSettings, extent: CGRect) -> CIImage {
        s.replacementImage.map { aspectFill($0, to: extent) } ?? CIImage(color: .black).cropped(to: extent)
    }

    private func blendWithMask(foreground: CIImage, background: CIImage, mask: CIImage) -> CIImage {
        let f = CIFilter.blendWithMask()
        f.inputImage = foreground
        f.backgroundImage = background
        f.maskImage = mask
        return f.outputImage ?? foreground
    }

    private func blend(_ a: CIImage, _ b: CIImage, amount: Double) -> CIImage {
        let d = CIFilter.dissolveTransition()
        d.inputImage = a
        d.targetImage = b
        d.time = Float(amount)
        return d.outputImage ?? b
    }

    private func aspectFill(_ img: CIImage, to rect: CGRect) -> CIImage {
        let scale = max(rect.width / img.extent.width, rect.height / img.extent.height)
        let scaled = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = (rect.width - scaled.extent.width) / 2 - scaled.extent.origin.x
        let dy = (rect.height - scaled.extent.height) / 2 - scaled.extent.origin.y
        return scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy)).cropped(to: rect)
    }

    // MARK: chroma key (hue range around green -> alpha 0)

    private func chromaKey(_ image: CIImage) -> CIImage {
        if chromaCube == nil { chromaCube = Self.makeChromaCube(size: 32, hueMin: 0.25, hueMax: 0.45) }
        let f = CIFilter.colorCubeWithColorSpace()   // the hue test is meant for ordinary (sRGB) colour values
        f.inputImage = image
        f.cubeDimension = 32
        f.cubeData = chromaCube!
        f.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        return f.outputImage ?? image
    }

    private static func makeChromaCube(size: Int, hueMin: CGFloat, hueMax: CGFloat) -> Data {
        var cube = [Float](repeating: 0, count: size * size * size * 4)
        var i = 0
        for z in 0..<size {
            let b = CGFloat(z) / CGFloat(size - 1)
            for y in 0..<size {
                let g = CGFloat(y) / CGFloat(size - 1)
                for x in 0..<size {
                    let r = CGFloat(x) / CGFloat(size - 1)
                    var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0, a: CGFloat = 0
                    UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&h, saturation: &s, brightness: &v, alpha: &a)
                    let isKey = h >= hueMin && h <= hueMax && s > 0.25 && v > 0.15
                    let alpha: Float = isKey ? 0 : 1
                    cube[i] = Float(r) * alpha
                    cube[i + 1] = Float(g) * alpha
                    cube[i + 2] = Float(b) * alpha
                    cube[i + 3] = alpha
                    i += 4
                }
            }
        }
        return cube.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    // MARK: buffers

    private func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pool == nil || poolSize != (width, height) {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
            pool = p
            poolSize = (width, height)
        }
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        return out
    }
}

/// Minimal Adobe .cube (3D LUT) parser.
enum CubeLUTParser {
    static func parse(_ text: String) -> LUTData? {
        var size = 0
        var values: [Float] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("LUT_3D_SIZE") {
                size = Int(line.split(whereSeparator: \.isWhitespace).last ?? "") ?? 0
                guard size >= 2, size <= 129 else { return nil }
                values.reserveCapacity(size * size * size * 4)
                continue
            }
            if line.first?.isLetter == true { continue }   // TITLE, DOMAIN_MIN, ...
            let parts = line.split(whereSeparator: \.isWhitespace).compactMap { Float($0) }
            if parts.count == 3 { values.append(contentsOf: [parts[0], parts[1], parts[2], 1]) }
        }
        guard size >= 2, values.count == size * size * size * 4 else { return nil }
        if size > 64 {      // Core Image takes at most 64 per side; 65-point LUTs are common
            values = shrink(values, from: size, to: 64)
            size = 64
        }
        return LUTData(size: size, data: values.withUnsafeBufferPointer { Data(buffer: $0) })
    }

    /// Trilinear resampling of an RGBA cube (red changes fastest).
    private static func shrink(_ v: [Float], from n: Int, to m: Int) -> [Float] {
        var out = [Float](repeating: 1, count: m * m * m * 4)
        let step = Float(n - 1) / Float(m - 1)
        func position(_ i: Int) -> (Int, Int, Float) {
            let x = Float(i) * step
            let lo = min(Int(x), n - 1)
            return (lo, min(lo + 1, n - 1), x - Float(lo))
        }
        func mix(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }
        func value(_ r: Int, _ g: Int, _ b: Int, _ c: Int) -> Float { v[(r + g * n + b * n * n) * 4 + c] }
        for bi in 0..<m {
            let (b0, b1, bt) = position(bi)
            for gi in 0..<m {
                let (g0, g1, gt) = position(gi)
                for ri in 0..<m {
                    let (r0, r1, rt) = position(ri)
                    let o = (ri + gi * m + bi * m * m) * 4
                    for c in 0..<3 {
                        let low = mix(mix(value(r0, g0, b0, c), value(r1, g0, b0, c), rt),
                                      mix(value(r0, g1, b0, c), value(r1, g1, b0, c), rt), gt)
                        let high = mix(mix(value(r0, g0, b1, c), value(r1, g0, b1, c), rt),
                                       mix(value(r0, g1, b1, c), value(r1, g1, b1, c), rt), gt)
                        out[o + c] = mix(low, high, bt)
                    }
                }
            }
        }
        return out
    }
}
