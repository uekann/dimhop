import Darwin

struct IPv4Subnet {
    let network: UInt32
    let mask: UInt32

    init?(_ cidr: String) {
        let parts = cidr.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let length = Int(parts[1]), (1...32).contains(length),
              let address = Self.address(String(parts[0])) else { return nil }
        mask = UInt32.max << (32 - length)
        network = address & mask
    }

    func contains(_ address: UInt32) -> Bool { address & mask == network }

    static func address(_ string: String) -> UInt32? {
        var value = in_addr()
        guard inet_pton(AF_INET, string, &value) == 1 else { return nil }
        return UInt32(bigEndian: value.s_addr)
    }

    static func connectedAddresses() -> Set<UInt32> {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        var addresses: Set<UInt32> = []
        var next: UnsafeMutablePointer<ifaddrs>? = head
        while let node = next {
            let interface = node.pointee
            next = interface.ifa_next
            let flags = Int32(bitPattern: interface.ifa_flags)
            guard flags & (IFF_UP | IFF_RUNNING) == (IFF_UP | IFF_RUNNING),
                  flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  String(cString: interface.ifa_name).hasPrefix("en"),
                  let address = interface.ifa_addr, Int32(address.pointee.sa_family) == AF_INET else { continue }
            let ipv4 = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            addresses.insert(UInt32(bigEndian: ipv4.s_addr))
        }
        return addresses
    }
}
