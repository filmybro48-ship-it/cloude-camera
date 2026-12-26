import Foundation
import Network
import UIKit

/// TCP server on port 5586 + Bonjour advertisement. One PC connection at a time.
final class TransportServer {
    static let portNumber: UInt16 = 5586

    var onConnect: (() -> Void)?
    var onDisconnect: (() -> Void)?
    var onControl: ((Data) -> Void)?
    /// Max queued bytes before droppable (P) frames are discarded; scaled to the bitrate by the engine.
    var sendBudgetBytes = 400_000

    private final class Client {
        let conn: NWConnection
        var pending = 0         // queued bytes, guarded by stateLock
        var spoke = false       // has sent a command, guarded by stateLock
        init(_ conn: NWConnection) { self.conn = conn }
    }

    private let queue = DispatchQueue(label: "cloudecam.net")
    // Guarded by stateLock (NOT queue.sync: the NWConnection state handler runs on `queue`,
    // and the engine calls send() from inside onConnect -> queue.sync there is a deadlock/crash).
    private let stateLock = NSLock()
    private var active: Client?

    var isConnected: Bool { stateLock.lock(); defer { stateLock.unlock() }; return active != nil }

    private var plainListener: NWListener?
    private var bonjourListener: NWListener?
    private var monitor: NWPathMonitor?
    private var started = false

    /// Two listeners: a plain one on the fixed port (works over the USB tunnel with no network at all, and
    /// lets the PC find the phone by scanning Wi-Fi), and a Bonjour-advertised one for automatic Wi-Fi discovery.
    func start() {
        started = true
        startListeners()
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] _ in self?.queue.asyncAfter(deadline: .now() + 0.5) { self?.ensureListeners() } }
        m.start(queue: queue)
        monitor = m
    }

    private func tcpParams() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        return NWParameters(tls: nil, tcp: tcp)
    }

    private func startListeners() {
        if plainListener == nil, let port = NWEndpoint.Port(rawValue: Self.portNumber),
           let l = try? NWListener(using: tcpParams(), on: port) {
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self, weak l] state in
                if case .failed = state {
                    l?.cancel()
                    self?.queue.asyncAfter(deadline: .now() + 1) { self?.plainListener = nil; self?.ensureListeners() }
                }
            }
            l.start(queue: queue)
            plainListener = l
        }
        if bonjourListener == nil, let l = try? NWListener(using: tcpParams()) {
            l.service = NWListener.Service(name: UIDevice.current.name, type: "_cloudecam._tcp")
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self, weak l] state in
                if case .failed = state {
                    l?.cancel()
                    self?.queue.asyncAfter(deadline: .now() + 1) { self?.bonjourListener = nil; self?.ensureListeners() }
                }
            }
            l.start(queue: queue)
            bonjourListener = l
        }
    }

    private func ensureListeners() {
        guard started else { return }
        startListeners()
    }

    func stop() {
        stateLock.lock(); let c = active; active = nil; stateLock.unlock()
        c?.conn.cancel()
        started = false
        monitor?.cancel(); monitor = nil
        plainListener?.cancel(); plainListener = nil
        bonjourListener?.cancel(); bonjourListener = nil
    }

    /// A new connection only replaces the current one once it sends a command (the PC apps do that at once).
    /// A Wi-Fi scan from another computer just connects and closes, and must not steal the stream.
    private func accept(_ c: NWConnection) {
        let client = Client(c)
        c.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.receiveHeader(client)
            case .failed: self?.drop(client)
            case .cancelled:
                self?.drop(client)
                client.conn.stateUpdateHandler = nil
            default: break
            }
        }
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self else { return }
            self.stateLock.lock(); let silent = !client.spoke; self.stateLock.unlock()
            if silent { client.conn.cancel() }
        }
    }

    private func promote(_ client: Client) {
        stateLock.lock()
        let firstWords = !client.spoke
        client.spoke = true
        let old = active
        if firstWords { active = client }
        stateLock.unlock()
        guard firstWords else { return }
        old?.conn.cancel()
        onConnect?()
    }

    private func drop(_ client: Client) {
        stateLock.lock()
        let wasActive = active === client
        if wasActive { active = nil }
        stateLock.unlock()
        client.conn.cancel()
        if wasActive { onDisconnect?() }
    }

    private func receiveHeader(_ client: Client) {
        client.conn.receive(minimumIncompleteLength: 8, maximumLength: 8) { [weak self] data, _, complete, error in
            guard let self else { return }
            guard let data, data.count == 8, error == nil else { self.drop(client); return }
            let bytes = [UInt8](data)
            let type = bytes[0]
            let len = Int(bytes[4]) | Int(bytes[5]) << 8 | Int(bytes[6]) << 16 | Int(bytes[7]) << 24
            if len > 1_000_000 || complete { self.drop(client); return }
            if len == 0 { self.receiveHeader(client); return }
            client.conn.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] payload, _, complete, error in
                guard let self else { return }
                guard let payload, payload.count == len else { self.drop(client); return }
                if type == PacketType.control.rawValue {
                    self.promote(client)
                    self.stateLock.lock(); let current = self.active === client; self.stateLock.unlock()
                    if current { self.onControl?(payload) }
                }
                if error != nil || complete { self.drop(client); return }
                self.receiveHeader(client)
            }
        }
    }

    /// Returns false if the packet was dropped (no connection or send queue too deep).
    @discardableResult
    func send(_ packet: Data, droppable: Bool) -> Bool {
        let n = packet.count
        stateLock.lock()
        guard let client = active, !(droppable && client.pending > sendBudgetBytes) else { stateLock.unlock(); return false }
        client.pending += n
        stateLock.unlock()
        client.conn.send(content: packet, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.stateLock.lock(); client.pending -= n; self.stateLock.unlock()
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
