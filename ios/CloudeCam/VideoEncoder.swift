import Foundation
import VideoToolbox
import CoreMedia

/// Hardware H.264 / HEVC encoder producing Annex-B access units (parameter sets prepended on key frames).
final class VideoEncoder {
    var onFrame: ((Data, Bool, UInt64) -> Void)?

    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var wantKeyFrame = true
    private var codec: VideoCodec = .hevc

    func configure(codec: VideoCodec, width: Int, height: Int, fps: Int, bitrate: Int) {
        invalidate()
        self.codec = codec
        var s: VTCompressionSession?
        // Apple's low-latency rate control is capped at roughly 50 fps for 4K HEVC (that was the "4K60 gives 48 fps" bug).
        // Keep it up to 1080p120 / 4K30 pixel rates; above that use the normal real-time encoder (still no frame delay).
        let pixelRate = Double(width) * Double(height) * Double(fps)
        var spec: [String: Any] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true]
        if pixelRate <= 1920.0 * 1080.0 * 120.0 * 1.01 { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String] = true }
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width), height: Int32(height),
            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil,
            compressionSessionOut: &s)
        guard status == noErr, let s else { return }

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
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate))
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 2))
        set(kVTCompressionPropertyKey_DataRateLimits,
            [NSNumber(value: bitrate * 3 / 2 / 8), NSNumber(value: 1)] as CFArray)
        VTCompressionSessionPrepareToEncodeFrames(s)

        lock.lock(); session = s; wantKeyFrame = true; lock.unlock()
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
        let s = session
        let force = wantKeyFrame
        wantKeyFrame = false
        lock.unlock()
        guard let s else { return }

        let props: CFDictionary? = force
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
            : nil
        VTCompressionSessionEncodeFrame(
            s, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
            duration: .invalid, frameProperties: props, infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer else { return }
            self?.handle(sampleBuffer)
        }
    }

    private func parameterSets(_ fmt: CMFormatDescription) -> [Data] {
        var sets: [Data] = []
        var count = 0
        let isHEVC = codec == .hevc
        func get(_ i: Int, _ p: inout UnsafePointer<UInt8>?, _ size: inout Int, _ cnt: UnsafeMutablePointer<Int>?) -> OSStatus {
            isHEVC
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &size, parameterSetCountOut: cnt, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &size, parameterSetCountOut: cnt, nalUnitHeaderLengthOut: nil)
        }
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

        let startCode: [UInt8] = [0, 0, 0, 1]
        var out = Data()
        if isKey {
            for ps in parameterSets(fmt) { out.append(contentsOf: startCode); out.append(ps) }
        }

        var total = 0
        var ptr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &total, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
              let base = ptr else { return }

        var offset = 0
        while offset + 4 <= total {
            var len: UInt32 = 0
            memcpy(&len, base + offset, 4)
            len = UInt32(bigEndian: len)
            offset += 4
            guard offset + Int(len) <= total else { break }
            out.append(contentsOf: startCode)
            out.append(UnsafeRawPointer(base + offset).assumingMemoryBound(to: UInt8.self), count: Int(len))
            offset += Int(len)
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let us = UInt64(max(0, CMTimeGetSeconds(pts) * 1_000_000))
        onFrame?(out, isKey, us)
    }
}
