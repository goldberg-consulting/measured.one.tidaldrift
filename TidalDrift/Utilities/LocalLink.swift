import Foundation
import Network

enum LocalLink {
    static func restrict(_ parameters: NWParameters, listener: Bool = false, routed: Bool) {
        parameters.includePeerToPeer = false
        guard !routed else { return }
        parameters.prohibitedInterfaceTypes = [.other, .cellular]
        if listener { parameters.acceptLocalOnly = true }
    }

    struct Subnet {
        let address: String
        let mask: String

        func contains(_ host: String) -> Bool {
            var local = in_addr(), remote = in_addr(), bits = in_addr()
            guard inet_pton(AF_INET, address, &local) == 1,
                  inet_pton(AF_INET, host, &remote) == 1,
                  inet_pton(AF_INET, mask, &bits) == 1, bits.s_addr != 0 else { return false }
            return (local.s_addr & bits.s_addr) == (remote.s_addr & bits.s_addr)
        }
    }

    static func subnets() -> [Subnet] {
        addresses().filter { $0.key.hasPrefix("en") }.map(\.value)
    }

    static func addresses() -> [String: Subnet] {
        let physical = Set(NetworkUtils.localNetworkAddresses().filter { $0.kind != .other }.map(\.address))
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [:] }
        defer { freeifaddrs(first) }
        var result: [String: Subnet] = [:]
        var cursor = first
        while let item = cursor?.pointee {
            cursor = item.ifa_next
            guard let addr = item.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  let mask = item.ifa_netmask, item.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let name = String(cString: item.ifa_name)
            func numeric(_ ptr: UnsafeMutablePointer<sockaddr>) -> String {
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var ip = UnsafeRawPointer(ptr).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                guard inet_ntop(AF_INET, &ip, &buffer, socklen_t(buffer.count)) != nil else { return "" }
                return String(cString: buffer)
            }
            let address = numeric(addr)
            if (name.hasPrefix("en") && physical.contains(address)) || name.hasPrefix("utun") {
                result[name] = Subnet(address: address, mask: numeric(mask))
            }
        }
        return result
    }

    static func candidates(_ hosts: [String]) -> [String] {
        guard let route = MetalTrust.shared.current else { return [] }
        return hosts.filter(route.allows)
    }
}
