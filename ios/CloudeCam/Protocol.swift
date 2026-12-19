import Foundation

/// Wire format: see docs/PROTOCOL.md
enum PacketType: UInt8 {
    case hello = 1
    case video = 2
    case control = 3
    case state = 4
}

enum VideoCodec: String, CaseIterable, Identifiable {
    case hevc = "HEVC"
    case h264 = "H.264"
    var id: String { rawValue }
    var wire: String { self == .hevc ? "hevc" : "h264" }
}

func makePacket(type: PacketType, flags: UInt8 = 0, payload: Data) -> Data {
    var d = Data(capacity: 8 + payload.count)
    d.append(type.rawValue)
    d.append(flags)
    d.append(contentsOf: [0, 0])
    var len = UInt32(payload.count).littleEndian
    withUnsafeBytes(of: &len) { d.append(contentsOf: $0) }
    d.append(payload)
    return d
}

func makeVideoPacket(annexB: Data, isKey: Bool, ptsUs: UInt64) -> Data {
    var payload = Data(capacity: 8 + annexB.count)
    var pts = ptsUs.littleEndian
    withUnsafeBytes(of: &pts) { payload.append(contentsOf: $0) }
    payload.append(annexB)
    return makePacket(type: .video, flags: isKey ? 1 : 0, payload: payload)
}
