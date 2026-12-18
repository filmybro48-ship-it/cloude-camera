import Foundation
import AVFoundation
import CoreMedia

/// Annex-B H.264/HEVC -> CMSampleBuffers -> AVSampleBufferDisplayLayer (hardware decode + display by the system).
final class VideoPipeline {
    let layer = AVSampleBufferDisplayLayer()
    private var hevc = true
    private var params: [Data] = []
    private var format: CMVideoFormatDescription?
    private let lock = NSLock()

    init() { layer.videoGravity = .resizeAspect }

    func reset(hevc: Bool) {
        lock.lock()
        self.hevc = hevc
        params = []
        format = nil
        lock.unlock()
        DispatchQueue.main.async { self.layer.flushAndRemoveImage() }
    }

    func decode(annexB: Data, ptsUs: UInt64) {
        lock.lock(); defer { lock.unlock() }
        var slices: [Data] = []
        var newParams: [Data] = []
        for nal in Self.splitNALs(annexB) {
            guard let first = nal.first else { continue }
            let type = hevc ? Int((first >> 1) & 0x3f) : Int(first & 0x1f)
            let isParam = hevc ? (32...34).contains(type) : (type == 7 || type == 8)
            if isParam { newParams.append(nal) }
            else if (hevc && type < 32) || (!hevc && (type == 1 || type == 5)) { slices.append(nal) }
        }
        if !newParams.isEmpty && newParams != params {
            params = newParams
            format = makeFormat(newParams)
        }
        guard let fmt = format, !slices.isEmpty else { return }

        var avcc = Data()
        for s in slices {
            var len = UInt32(s.count).bigEndian
            withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
            avcc.append(s)
        }
        var block: CMBlockBuffer?
        let n = avcc.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n,
                                                 blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: n, flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block else { return }
        let ok = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: n)
        }
        guard ok == kCMBlockBufferNoErr else { return }

        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: CMTimeValue(ptsUs), timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = n
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: fmt, sampleCount: 1,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb) == noErr,
              let sb else { return }
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(arr) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        DispatchQueue.main.async {
            if self.layer.status == .failed { self.layer.flush() }
            self.layer.enqueue(sb)
        }
    }

    private func makeFormat(_ sets: [Data]) -> CMVideoFormatDescription? {
        var fmt: CMVideoFormatDescription?
        let ptrs = sets.map { d -> UnsafePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
            d.copyBytes(to: p, count: d.count)
            return UnsafePointer(p)
        }
        defer { ptrs.forEach { $0.deallocate() } }
        let sizes = sets.map { $0.count }
        let status: OSStatus = hevc
            ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count,
                  parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4,
                  extensions: nil, formatDescriptionOut: &fmt)
            : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count,
                  parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4,
                  formatDescriptionOut: &fmt)
        return status == noErr ? fmt : nil
    }

    /// Splits an Annex-B byte stream into NAL units (without start codes).
    static func splitNALs(_ data: Data) -> [Data] {
        let b = [UInt8](data)
        var starts: [Int] = []   // index of first byte after a start code
        var i = 0
        while i + 3 <= b.count {
            if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 { starts.append(i + 3); i += 3 } else { i += 1 }
        }
        var out: [Data] = []
        for (k, s) in starts.enumerated() {
            var e = k + 1 < starts.count ? starts[k + 1] - 3 : b.count
            while e > s && b[e - 1] == 0 && k + 1 < starts.count { e -= 1 }   // 4-byte start code's leading zero
            if e > s { out.append(Data(b[s..<e])) }
        }
        return out
    }
}
