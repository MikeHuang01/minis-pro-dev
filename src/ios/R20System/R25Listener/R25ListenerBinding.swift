import Darwin
import Foundation
import Network

struct R25ListenerBinding: Sendable {
    let address: IPv4Address
    private let subnet: (address: UInt32, mask: UInt32)?

    private init(address: IPv4Address, subnet: (UInt32, UInt32)? = nil) {
        self.address = address
        self.subnet = subnet
    }

    static let loopback = R25ListenerBinding(address: .loopback)

    static func privateIPv4(_ value: UInt32) -> Bool {
        value >> 24 == 10 || value >> 20 == 0xAC1 || value >> 16 == 0xC0A8
    }

    static func admitsLANPeer(_ peer: UInt32, address: UInt32, mask: UInt32) -> Bool {
        privateIPv4(peer) && (peer & mask) == (address & mask)
    }

    func admits(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        // A peer delivered by NWListener may carry an interface scope (lo0),
        // whereas the literal bind address does not. Compare network bytes,
        // not the scoped NWEndpoint or its debug description.
        let bytes: Data
        switch host {
        case .ipv4(let peer): bytes = peer.rawValue
        case .ipv6(let peer):
            let raw = peer.rawValue
            guard raw.count == 16, raw.prefix(12).elementsEqual([UInt8](repeating: 0, count: 10) + [255, 255]) else { return false }
            bytes = Data(raw.suffix(4))
        case .name(let literal, _):
            // Never resolve a hostname supplied by a client.
            guard let peer = IPv4Address(literal) else { return false }
            bytes = peer.rawValue
        @unknown default: return false
        }
        guard let subnet else { return bytes == address.rawValue }
        guard let value = Self.value(bytes) else { return false }
        return Self.admitsLANPeer(value, address: subnet.address, mask: subnet.mask)
    }

    func authorities(port: UInt16) -> Set<String> {
        let host = "\(address)"
        let names = subnet == nil ? [host, "localhost"] : [host]
        return Set(names.map { "\($0):\(port)" } + (port == 80 ? names : []))
    }

    static func lan() -> Self? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(first) }
        var candidates: [(name: String, address: IPv4Address, value: UInt32, mask: UInt32)] = []
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = current {
            let info = entry.pointee
            current = info.ifa_next
            guard let namePointer = info.ifa_name, let address = info.ifa_addr, let mask = info.ifa_netmask,
                  address.pointee.sa_family == UInt8(AF_INET), mask.pointee.sa_family == UInt8(AF_INET),
                  address.pointee.sa_len >= 8, mask.pointee.sa_len >= 8,
                  info.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  info.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0 else { continue }
            let name = String(cString: namePointer)
            // iOS Wi-Fi and attached Ethernet are enN. No cellular, tunnels or peer-to-peer interfaces.
            guard name.hasPrefix("en"), !name.dropFirst(2).isEmpty,
                  name.dropFirst(2).utf8.allSatisfy({ (48...57).contains($0) }) else { continue }
            var addressBytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            var maskBytes = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let data = withUnsafeBytes(of: &addressBytes) { Data($0) }
            let netmask = withUnsafeBytes(of: &maskBytes) { Data($0) }
            guard let ipv4 = IPv4Address(data), let ip = value(data), privateIPv4(ip),
                  let bits = value(netmask), bits != 0 else { continue }
            let hostBits = ~bits
            guard hostBits & (hostBits &+ 1) == 0 else { continue }
            candidates.append((name, ipv4, ip, bits))
        }
        // Select one exact address. Never fall back to a wildcard if no private LAN exists.
        guard let best = candidates.min(by: { ($0.name, $0.value) < ($1.name, $1.value) }) else { return nil }
        return R25ListenerBinding(address: best.address, subnet: (best.value, best.mask))
    }

    private static func value(_ data: Data) -> UInt32? {
        guard data.count == 4 else { return nil }
        return data.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }
}

struct R25ListenerRateLimit {
    let capacity: Double
    let perSecond: Double
    private var tokens: Double
    private var last: Double

    init(capacity: Double, perSecond: Double, now: Double) {
        self.capacity = capacity
        self.perSecond = perSecond
        self.tokens = capacity
        self.last = now
    }

    mutating func take(now: Double) -> Bool {
        if now > last {
            tokens = min(capacity, tokens + (now - last) * perSecond)
            last = now
        }
        guard tokens >= 1 else { return false }
        tokens -= 1
        return true
    }
}
