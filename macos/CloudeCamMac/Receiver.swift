import Foundation
import AVFoundation
import SwiftUI
import Darwin

/// Connects to the iPhone (USB through usbmuxd, or Wi-Fi by IP), reads CloudeCam packets and feeds the video pipeline.
final class Receiver: ObservableObject {
    @Published var status = "Searching for iPhone (plug in via USB and open CloudeCam)..."
    @Published var streamInfo = ""
    @Published var wifiHost = ""

    let pipeline = VideoPipeline()
    private var thread: Thread?
    private var running = true
    private var wifiRequested = false
    private let phonePort: UInt16 = 5586

    init() {
        thread = Thread { [weak self] in self?.loop() }
        thread?.name = "cloudecam.receiver"
        thread?.start()
    }

    func connectWifi() { wifiRequested = !wifiHost.trimmingCharacters(in: .whitespaces).isEmpty }

    private func setStatus(_ s: String) { DispatchQueue.main.async { self.status = s } }

    // MARK: connection loop

    private func loop() {
        while running {
            var fd: Int32 = -1
            var via = ""
            if wifiRequested {
                fd = tcpConnect(host: wifiHost.trimmingCharacters(in: .whitespaces), port: phonePort)
                via = "Wi-Fi"
            }
            if fd < 0, let id = Usbmux.firstDeviceID() {
                fd = Usbmux.connect(deviceID: id, port: phonePort)
                via = "USB"
            }
            if fd < 0 {
                setStatus("Searching for iPhone (USB needs the phone unlocked and trusted; or enter its Wi-Fi IP)...")
                Thread.sleep(forTimeInterval: 1.5)
                continue
            }
            setStatus("Connected via \(via)")
            run(fd: fd, via: via)
            close(fd)
            setStatus("Disconnected")
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    private func run(fd: Int32, via: String) {
        sendControl(fd, "{\"cmd\":\"keyframe\"}")
        while running {
            guard let header = readAll(fd, 8) else { return }
            let type = header[0]
            let len = Int(header[4]) | Int(header[5]) << 8 | Int(header[6]) << 16 | Int(header[7]) << 24
            if len > 64 << 20 { return }
            var payload = Data()
            if len > 0 { guard let p = readAll(fd, len) else { return }; payload = p }

            switch type {
            case 1: // HELLO
                let json = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] ?? [:]
                let codec = json["codec"] as? String ?? "h264"
                let w = json["width"] as? Int ?? 0, h = json["height"] as? Int ?? 0, fps = json["fps"] as? Int ?? 0
                pipeline.reset(hevc: codec == "hevc")
                DispatchQueue.main.async { self.streamInfo = "\(codec.uppercased()) \(w)x\(h)@\(fps) via \(via)" }
                sendControl(fd, "{\"cmd\":\"keyframe\"}")
            case 2: // VIDEO
                guard payload.count > 8 else { continue }
                var us: UInt64 = 0
                _ = withUnsafeMutableBytes(of: &us) { payload.copyBytes(to: $0, from: 0..<8) }
                pipeline.decode(annexB: payload.subdata(in: 8..<payload.count), ptsUs: us)
            default: break
            }
        }
    }

    // MARK: sockets

    private func readAll(_ fd: Int32, _ n: Int) -> Data? {
        var data = Data(count: n)
        var got = 0
        let ok: Bool = data.withUnsafeMutableBytes { buf in
            while got < n {
                let r = recv(fd, buf.baseAddress!.advanced(by: got), n - got, 0)
                if r <= 0 { return false }
                got += r
            }
            return true
        }
        return ok ? data : nil
    }

    private func sendControl(_ fd: Int32, _ json: String) {
        let body = Array(json.utf8)
        var pkt: [UInt8] = [3, 0, 0, 0]
        var len = UInt32(body.count).littleEndian
        withUnsafeBytes(of: &len) { pkt.append(contentsOf: $0) }
        pkt.append(contentsOf: body)
        _ = pkt.withUnsafeBytes { send(fd, $0.baseAddress, pkt.count, 0) }
    }

    private func tcpConnect(host: String, port: UInt16) -> Int32 {
        var hints = addrinfo(); hints.ai_family = AF_INET; hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let ai = res else { return -1 }
        defer { freeaddrinfo(res) }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 { return -1 }
        if Darwin.connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) != 0 { close(fd); return -1 }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }
}

/// usbmuxd client over the unix socket /var/run/usbmuxd (plist protocol).
enum Usbmux {
    private static func open() -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 { return -1 }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = "/var/run/usbmuxd"
        withUnsafeMutablePointer(to: &addr.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: 104) { _ = strncpy($0, path, 103) }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, len) }
        }
        if rc != 0 { close(fd); return -1 }
        return fd
    }

    private static func request(_ fd: Int32, _ dict: [String: Any]) -> [String: Any]? {
        var d = dict
        d["ClientVersionString"] = "cloudecam"
        d["ProgName"] = "cloudecam"
        guard let body = try? PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0) else { return nil }
        var header = [UInt32(16 + body.count), 1, 8, 1].map { $0.littleEndian }
        let h = Data(bytes: &header, count: 16)
        let pkt = h + body
        let sent = pkt.withUnsafeBytes { send(fd, $0.baseAddress, pkt.count, 0) }
        if sent != pkt.count { return nil }
        var rh = [UInt8](repeating: 0, count: 16)
        if !recvAll(fd, &rh, 16) { return nil }
        let total = Int(rh[0]) | Int(rh[1]) << 8 | Int(rh[2]) << 16 | Int(rh[3]) << 24
        guard total >= 16, total < 1 << 20 else { return nil }
        var payload = [UInt8](repeating: 0, count: total - 16)
        if !payload.isEmpty && !recvAll(fd, &payload, payload.count) { return nil }
        return (try? PropertyListSerialization.propertyList(from: Data(payload), options: [], format: nil)) as? [String: Any]
    }

    private static func recvAll(_ fd: Int32, _ buf: UnsafeMutableRawPointer, _ n: Int) -> Bool {
        var got = 0
        while got < n {
            let r = recv(fd, buf.advanced(by: got), n - got, 0)
            if r <= 0 { return false }
            got += r
        }
        return true
    }

    static func firstDeviceID() -> Int? {
        let fd = open()
        if fd < 0 { return nil }
        defer { close(fd) }
        guard let reply = request(fd, ["MessageType": "ListDevices"]),
              let list = reply["DeviceList"] as? [[String: Any]],
              let id = list.first?["DeviceID"] as? Int else { return nil }
        return id
    }

    /// On success the returned fd is a raw tunnel to the device port.
    static func connect(deviceID: Int, port: UInt16) -> Int32 {
        let fd = open()
        if fd < 0 { return -1 }
        let reply = request(fd, ["MessageType": "Connect", "DeviceID": deviceID, "PortNumber": Int(port.byteSwapped)])
        if let n = reply?["Number"] as? Int, n == 0 { return fd }
        close(fd)
        return -1
    }
}
