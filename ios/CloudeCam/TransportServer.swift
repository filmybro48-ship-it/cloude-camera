import Foundation
import Network
import UIKit

/// TCP server on port 5586 + Bonjour advertisement. One PC connection at a time.
final class TransportServer {
    static let portNumber: UInt16 = 5586

    var onConnect: (() -> Void)?
    var onDisconnect: (() -> Void)?
    var onControl: ((Data) -> Void)?

    private let queue = DispatchQueue(label: "cloudecam.net")
    private var listener: NWListener?
    private var connection: NWConnection?
    // Guarded by stateLock (NOT queue.sync: the NWConnection state handler runs on `queue`,
    // and the engine calls send() from inside onConnect -> queue.sync there is a deadlock/crash).
    private let stateLock = NSLock()
    private var pendingBytes = 0

    var isConnected: Bool { stateLock.lock(); defer { stateLock.unlock() }; return connection != nil }

    func start() {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.includePeerToPeer = false
        guard let port = NWEndpoint.Port(rawValue: Self.portNumber),
              let l = try? NWListener(using: params, on: port) else { return }
        l.service = NWListener.Service(name: UIDevice.current.name, type: "_cloudecam._tcp")
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { state in
            if case .failed = state { /* will be restarted by engine on foreground */ }
        }
        l.start(queue: queue)
        listener = l
    }

    func stop() {
        stateLock.lock(); let c = connection; connection = nil; stateLock.unlock()
        c?.cancel()
        listener?.cancel()
        listener = nil
    }

    private func accept(_ c: NWConnection) {
        stateLock.lock()
        let old = connection
        connection = c
        pendingBytes = 0
        stateLock.unlock()
        old?.cancel()
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c else { return }
            switch state {
            case .ready:
                self.onConnect?()
                self.receiveHeader(c)
            case .failed, .cancelled:
                self.drop(c)
            default: break
            }
        }
        c.start(queue: queue)
    }

    private func drop(_ c: NWConnection) {
        stateLock.lock()
        let isCurrent = connection === c
        if isCurrent { connection = nil }
        stateLock.unlock()
        guard isCurrent else { return }
        c.cancel()
        onDisconnect?()
    }

    private func receiveHeader(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 8, maximumLength: 8) { [weak self] data, _, complete, error in
            guard let self else { return }
            guard let data, data.count == 8, error == nil else {
                if error != nil || complete { self.drop(c) }
                return
            }
            let bytes = [UInt8](data)
            let type = bytes[0]
            let len = Int(UInt32(bytes[4]) | UInt32(bytes[5]) << 8 | UInt32(bytes[6]) << 16 | UInt32(bytes[7]) << 24)
            if len == 0 || len > 1_000_000 {
                if len > 1_000_000 { self.drop(c); return }
                self.receiveHeader(c)
                return
            }
            c.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] payload, _, complete, error in
                guard let self else { return }
                if let payload, payload.count == len, type == PacketType.control.rawValue {
                    self.onControl?(payload)
                }
                if error != nil || complete { self.drop(c); return }
                self.receiveHeader(c)
            }
        }
    }

    /// Returns false if the packet was dropped (no connection or send queue too deep).
    @discardableResult
    func send(_ packet: Data, droppable: Bool) -> Bool {
        stateLock.lock()
        guard let c = connection else { stateLock.unlock(); return false }
        if droppable && pendingBytes > 2_000_000 { stateLock.unlock(); return false }
        pendingBytes += packet.count
        stateLock.unlock()
        let n = packet.count
        c.send(content: packet, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.stateLock.lock(); self.pendingBytes -= n; self.stateLock.unlock()
        })
        return true
    }

    static func localIPv4Addresses() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                result.append(String(cString: host))
            }
        }
        return result
    }
}
