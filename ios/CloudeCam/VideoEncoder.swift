import Foundation
import VideoToolbox
import CoreMedia

/// Hardware H.264 / HEVC encoder producing Annex-B access units (parameter sets prepended on key frames).
final class VideoEncoder {
    var onFrame: ((Data, Bool, UInt64) -> Void)?
    /// The hardware encoder stopped working (iOS takes it away while the app is in the background).
    var onError: (() -> Void)?

    private let lock = NSLock()
    private var session: VTCompressionSession?     // guarded by lock, like the next three
    private var wantKeyFrame = true
    private var width = 0, height = 0

    /// Builds a new session. `willStart` runs after the old one is flushed and before the new one can emit anything.
    func configure(codec: VideoCodec, width: Int, height: Int, fps: Int, bitrate: Int, willStart: () -> Void) -> Bool {
        invalidate()
        // Apple's low-latency rate control is capped at roughly 50 fps for 4K HEVC (that was the "4K60 gives 48 fps" bug).
        // Keep it up to 1080p120 / 4K30 pixel rates; above that use the normal real-time encoder (still no frame delay).
        let pixelRate = Double(width) * Double(height) * Double(fps)
        var spec: [String: Any] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true]
        if pixelRate <= 1920.0 * 1080.0 * 120.0 * 1.01 { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String] = true }
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width), height: Int32(height),
            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil,
            compressionSessionOut: &created)
        guard status == noErr, let s = created else { return false }

        func set(_ key: CFString, _ value: CFTypeRef) {
            VTSessionSetProperty(s, key: key, value: value)
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_ProfileLevel,
            codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        // A delay of 0 serialises the hardware encoder: fine up to 4K60, but it caps 4K120 at ~80 fps. Allow a few frames in flight above that.
        set(kVTCompressionPropertyKey_MaxFrameDelayCount, NSNumber(value: pixelRate > 3840.0 * 2160.0 * 60.0 * 1.01 ? 4 : 0))
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 2))
        apply(bitrate: bitrate, to: s)
        VTCompressionSessionPrepareToEncodeFrames(s)

        willStart()
        lock.lock()
        session = s
        self.width = width
        self.height = height
        wantKeyFrame = true
        lock.unlock()
        return true
    }

    /// Changes the bitrate of the running session (no restart, no picture hiccup).
    func setBitrate(_ bitrate: Int) {
        lock.lock(); let s = session; lock.unlock()
        if let s { apply(bitrate: bitrate, to: s) }
    }

    private func apply(bitrate: Int, to s: VTCompressionSession) {
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits,
                             value: [NSNumber(value: bitrate * 3 / 2 / 8), NSNumber(value: 1)] as CFArray)
    }

    func invalidate() {
        lock.lock()
        let s = session
        session = nil
        lock.unlock()
        if let s {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
        }
    }

    func requestKeyFrame() {
        lock.lock(); wantKeyFrame = true; lock.unlock()
    }

    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        lock.lock()
        // A frame of another size (right after a mode or crop change) waits for the matching session.
        guard let s = session, CVPixelBufferGetWidth(pixelBuffer) == width, CVPixelBufferGetHeight(pixelBuffer) == height else {
            lock.unlock()
            return
        }
        let force = wantKeyFrame
        wantKeyFrame = false
        lock.unlock()

        let props: CFDictionary? = force
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
            : nil
        let status = VTCompressionSessionEncodeFrame(
            s, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
            duration: .invalid, frameProperties: props, infoFlagsOut: nil
        ) { [weak self] result, _, sampleBuffer in
            if result != noErr { self?.onError?(); return }
            if let sampleBuffer { self?.handle(sampleBuffer) }     // nil: the encoder skipped this frame
        }
        if status != noErr {
            requestKeyFrame()
            onError?()
        }
    }

    private func parameterSets(_ fmt: CMFormatDescription) -> [Data] {
        let isHEVC = CMFormatDescriptionGetMediaSubType(fmt) == kCMVideoCodecType_HEVC
        func get(_ i: Int, _ p: inout UnsafePointer<UInt8>?, _ size: inout Int, _ cnt: UnsafeMutablePointer<Int>?) -> OSStatus {
            isHEVC
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &size, parameterSetCountOut: cnt, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &size, parameterSetCountOut: cnt, nalUnitHeaderLengthOut: nil)
        }
        var sets: [Data] = []
        var count = 0
        var p0: UnsafePointer<UInt8>?; var s0 = 0
        _ = get(0, &p0, &s0, &count)
        for i in 0..<count {
            var p: UnsafePointer<UInt8>?; var size = 0
            if get(i, &p, &size, nil) == noErr, let p { sets.append(Data(bytes: p, count: size)) }
        }
        return sets
    }

    private func handle(_ sb: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(sb),
              let fmt = CMSampleBufferGetFormatDescription(sb) else { return }

        var isKey = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let first = arr.first {
            isKey = !((first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        }

        var out = Data()
        if isKey {
            let startCode: [UInt8] = [0, 0, 0, 1]
            for ps in parameterSets(fmt) { out.append(contentsOf: startCode); out.append(ps) }
        }

        let head = out.count
        let total = CMBlockBufferGetDataLength(block)
        guard total > 4 else { return }
        out.count = head + total
        let copied = out.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Bool in
            guard let base = buffer.baseAddress?.advanced(by: head),
                  CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: base) == kCMBlockBufferNoErr
            else { return false }
            // Annex-B: each 4-byte NAL length becomes a start code, in place.
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            var offset = 0
            while offset + 4 <= total {
                let length = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
                if length > total - offset - 4 { break }
                bytes[offset] = 0; bytes[offset + 1] = 0; bytes[offset + 2] = 0; bytes[offset + 3] = 1
                offset += 4 + length
            }
            return true
        }
        guard copied else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let us = UInt64(max(0, CMTimeGetSeconds(pts) * 1_000_000))
        onFrame?(out, isKey, us)
    }
}
