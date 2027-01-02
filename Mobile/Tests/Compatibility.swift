import Foundation
import Network

@main
struct Compatibility {
    static func main() {
        let mobile = Pairing()
        let host = HostPairing(request: mobile.request, password: "test password", from: .hostPort(host: "192.168.1.10", port: 5904))!
        let reply = mobile.answer(host.payload, password: "test password")!
        precondition(host.verifies(reply.proof))
        precondition(mobile.answer(host.payload, password: "wrong") == nil)
        precondition(mobile.answer(host.payload.dropLast(), password: "test password") == nil)
        precondition(Pairing().answer(host.payload, password: "test password") == nil)
        let image = Data([0xff, 0xd8, 0xff, 0xd9])
        let record = MobileMirror.record(image, sequence: 1, key: reply.key)!
        precondition(MobileMirror.length(record.prefix(4)) == record.count - 4)
        let sealed = Data(record.dropFirst(4))
        precondition(MobileMirror.frame(sealed, sequence: 1, key: host.key) == image)
        precondition(MobileMirror.frame(sealed, sequence: 2, key: host.key) == nil)
        precondition(MobileMirror.length(Data(repeating: 255, count: 4)) == nil)
        precondition(MobileMirror.length(Data([0, 0, 0, 37])) == nil)
        precondition(MobileMirror.record(Data(), sequence: 2, key: reply.key)?.count == 42)
        precondition(MobileMirror.invitation().count == 12)
        func allowed(_ ip: UInt32) -> Bool { MobileLAN.accepts(ip, local: 0xc0a80101, mask: 0xffffff00) }
        precondition(allowed(0xc0a80102))
        for ip: UInt32 in [0xc0a80101,0xc0a80100,0xc0a801ff,0xc0a80202,0x7f000001,0x08080808] {
            precondition(!allowed(ip))
        }
        let smb = Discovery.Record(name: "Office", address: "192.168.1.2", type: "_smb._tcp", ready: false)
        let metal = Discovery.Record(name: "Studio", address: smb.address, type: "_tidaldrift-cast._udp", ready: true)
        let other = Discovery.Record(name: "Office", address: "192.168.1.3", type: "_rfb._tcp", ready: false)
        let rows = Discovery.computers([smb, other, metal])
        precondition(rows.count == 2 && rows[0].ready && rows[0].name == "Studio")
        precondition(!rows[1].ready && rows[1].screenSharingReady && rows[1].isConnectable && rows[1].screenSharingPort == 5900)
        precondition(rows[0].matches("smb") && rows[1].matches("screen") && rows[0].matches(".2"))
        precondition(!Discovery.computers([smb])[0].ready && !Discovery.computers([smb])[0].isConnectable && !rows[1].matches("localcast"))
        precondition(MobileLAN.parseHostPort("192.168.1.16:5901", defaultPort: 5900)?.port == 5901)
        precondition(MobileLAN.parseHostPort("192.168.1.16", defaultPort: 5900)?.port == 5900)
        precondition(MobileLAN.parseHostPort("192.168.1.16:0", defaultPort: 5900) == nil)

        // Multi-homed Mac coalescing (Ethernet Metal IP + Wi-Fi RFB/SMB/TidalDrift IP)
        let wifiRFB = Discovery.Record(
            name: "Eli\u{2019}s MacBook Pro", address: "192.168.1.63", type: "_rfb._tcp",
            ready: false, hostName: "Elis-MacBook-Pro.local.", addresses: ["192.168.1.63", "192.168.1.16"]
        )
        let wifiPeer = Discovery.Record(
            name: "Eli\u{2019}s-MacBook-Pro", address: "192.168.1.63", type: "_tidaldrift._tcp",
            ready: false, hostName: "Elis-MacBook-Pro.local.", peerId: "peer-abc",
            displayName: "Eli Studio", addresses: ["192.168.1.16", "192.168.1.63"]
        )
        let ethMetal = Discovery.Record(
            name: "Eli\u{2019}s-MacBook-Pro", address: "192.168.1.16", type: "_tidaldrift-cast._udp",
            ready: true, hostName: "Elis-MacBook-Pro.local.", peerId: "peer-abc",
            addresses: ["192.168.1.16"]
        )
        let coalesced = Discovery.computers([wifiRFB, wifiPeer, ethMetal])
        precondition(coalesced.count == 1)
        precondition(coalesced[0].ready)
        precondition(coalesced[0].address == "192.168.1.16")
        precondition(coalesced[0].name == "Eli Studio")
        precondition(coalesced[0].allAddresses == ["192.168.1.16", "192.168.1.63"])
        precondition(coalesced[0].matches("MacBook Pro"))
        precondition(coalesced[0].matches("Eli's MacBook"))
        precondition(coalesced[0].matches("Eli\u{2019}s MacBook"))
        precondition(coalesced[0].matches("Eli Studio"))
        precondition(coalesced[0].matches("192.168.1.63"))
        precondition(coalesced[0].matches("192.168.1.16"))
        precondition(coalesced[0].matches("Screen Sharing") && coalesced[0].matches("LocalCast"))

        // Same hostName coalesces even before peerId/addrs arrive, preferring space-separated name when no tdname
        let splitRfb = Discovery.Record(name: "Eli\u{2019}s MacBook Pro", address: "192.168.1.63", type: "_rfb._tcp", ready: false, hostName: "Elis-MacBook-Pro.local.")
        let splitCast = Discovery.Record(name: "Eli\u{2019}s-MacBook-Pro", address: "192.168.1.16", type: "_tidaldrift-cast._udp", ready: true, hostName: "Elis-MacBook-Pro.local.")
        let mergedByHost = Discovery.computers([splitRfb, splitCast])
        precondition(mergedByHost.count == 1 && mergedByHost[0].ready && mergedByHost[0].address == "192.168.1.16")
        precondition(mergedByHost[0].name == "Eli\u{2019}s MacBook Pro")
        precondition(mergedByHost[0].matches("Eli's MacBook Pro") && mergedByHost[0].matches("Elis-MacBook-Pro"))

        // Distinct peerIds sharing a hostname must never merge
        let peerA = Discovery.Record(name: "Mac A", address: "192.168.1.10", type: "_tidaldrift._tcp", ready: false, hostName: "shared.local.", peerId: "id-a")
        let peerB = Discovery.Record(name: "Mac B", address: "192.168.1.11", type: "_tidaldrift-cast._udp", ready: true, hostName: "shared.local.", peerId: "id-b")
        precondition(Discovery.computers([peerA, peerB]).count == 2)

        precondition(MobileLAN.isValidIPv4(" 192.168.1.16 ") && !MobileLAN.isValidIPv4("999.1.1.1"))
        precondition(Discovery.parseAddrsTXT("192.168.1.16|ethernet,192.168.1.63|wifi") == ["192.168.1.16", "192.168.1.63"])

        // WiFiman VPN / utun* + cross-subnet routing + public IP rejection tests
        func iface(_ name: String, _ ip: String, _ mask: String = "255.255.255.255") -> MobileLAN.Interface {
            MobileLAN.Interface(name: name, address: MobileLAN.parseIPv4(ip)!, mask: MobileLAN.parseIPv4(mask)!)
        }

        let homeWifi = iface("en0", "192.168.1.42", "255.255.255.0")
        let hotelWifi = iface("en0", "172.20.10.3", "255.255.255.0")
        let overlappingHotelWifi = iface("en0", "192.168.1.50", "255.255.255.0")
        let wifimanTunnel = iface("utun4", "192.168.2.5")
        let wireguardTenTunnel = iface("utun5", "10.8.0.2", "255.255.255.0")
        let cgnatTunnel = iface("utun6", "100.64.10.2")
        let ipsecTunnel = iface("ipsec0", "192.168.3.2")
        let systemLinkLocalUtun = iface("utun0", "169.254.10.1", "255.255.0.0")
        let bogusPublicUtun = iface("utun1", "203.0.113.5")

        // Direct LAN match without VPN
        let directRoute = MobileLAN.route(for: "192.168.1.16", interfaces: [homeWifi])
        precondition(directRoute == MobileLAN.Route(kind: .lan, interface: "en0", source: "192.168.1.42"))
        // Different subnet without VPN is rejected
        precondition(MobileLAN.route(for: "192.168.1.16", interfaces: [hotelWifi]) == nil)
        // System link-local or public utun interfaces do NOT count as active VPN
        precondition(MobileLAN.activeVPNInterfaces(in: [hotelWifi, systemLinkLocalUtun, bogusPublicUtun]).isEmpty)
        precondition(MobileLAN.route(for: "192.168.1.16", interfaces: [hotelWifi, systemLinkLocalUtun, bogusPublicUtun]) == nil)

        // WiFiman VPN (utun* + cross-subnet home LAN target) over cellular (no en*) or remote Wi-Fi
        let cellularVpnRoute = MobileLAN.route(for: "192.168.1.16", interfaces: [wifimanTunnel])
        precondition(cellularVpnRoute == MobileLAN.Route(kind: .vpn, interface: "utun4", source: "192.168.2.5"))
        let hotelVpnRoute = MobileLAN.route(for: "192.168.1.16", interfaces: [hotelWifi, wifimanTunnel])
        precondition(hotelVpnRoute == MobileLAN.Route(kind: .vpn, interface: "utun4", source: "192.168.2.5"))
        let tenVpnRoute = MobileLAN.route(for: "192.168.1.16", interfaces: [hotelWifi, wireguardTenTunnel])
        precondition(tenVpnRoute == MobileLAN.Route(kind: .vpn, interface: "utun5", source: "10.8.0.2"))
        let cgnatToLanRoute = MobileLAN.route(for: "192.168.1.16", interfaces: [hotelWifi, cgnatTunnel])
        precondition(cgnatToLanRoute == MobileLAN.Route(kind: .vpn, interface: "utun6", source: "100.64.10.2"))
        let cgnatToCgnatRoute = MobileLAN.route(for: "100.64.10.9", interfaces: [hotelWifi, wifimanTunnel, cgnatTunnel])
        precondition(cgnatToCgnatRoute == MobileLAN.Route(kind: .vpn, interface: "utun6", source: "100.64.10.2"))
        let ipsecRoute = MobileLAN.route(for: "192.168.1.16", interfaces: [hotelWifi, ipsecTunnel])
        precondition(ipsecRoute == MobileLAN.Route(kind: .vpn, interface: "ipsec0", source: "192.168.3.2"))

        // Kernel routedSource picks the exact tunnel when multiple VPNs exist or hotel Wi-Fi overlaps home LAN
        let multiVpnPicked = MobileLAN.route(
            for: "192.168.1.16",
            interfaces: [cgnatTunnel, wifimanTunnel],
            routedSource: wifimanTunnel.address
        )
        precondition(multiVpnPicked == MobileLAN.Route(kind: .vpn, interface: "utun4", source: "192.168.2.5"))
        let overlappingHotelPickedVpn = MobileLAN.route(
            for: "192.168.1.16",
            interfaces: [overlappingHotelWifi, wifimanTunnel],
            routedSource: wifimanTunnel.address
        )
        precondition(overlappingHotelPickedVpn == MobileLAN.Route(kind: .vpn, interface: "utun4", source: "192.168.2.5"))

        // Public, loopback, link-local, multicast, broadcast, and self IPs MUST be rejected even over active VPN
        for rejected in [
            "8.8.8.8", "1.1.1.1", "93.184.216.34", "100.63.255.255", "100.128.0.1",
            "172.15.255.255", "172.32.0.1", "192.169.1.1", "169.254.1.1",
            "127.0.0.1", "224.0.0.251", "255.255.255.255", "0.0.0.0",
            "192.168.2.5", "10.0.0.0", "192.168.0.0", "192.168.255.255"
        ] {
            precondition(
                MobileLAN.route(for: rejected, interfaces: [hotelWifi, wifimanTunnel, cgnatTunnel]) == nil,
                "Expected \(rejected) to be rejected"
            )
            precondition(
                MobileLAN.route(for: rejected, interfaces: [wifimanTunnel], routedSource: wifimanTunnel.address) == nil,
                "Expected routed \(rejected) to be rejected"
            )
        }

        // NWParameters binding differs cleanly between direct LAN and VPN
        let targetEndpoint = NWEndpoint.hostPort(host: "192.168.1.16", port: 5904)
        let lanParams = NWParameters.udp
        precondition(MobileLAN.bind(lanParams, to: targetEndpoint, route: directRoute!))
        precondition(lanParams.includePeerToPeer == false)
        precondition(lanParams.prohibitedInterfaceTypes?.contains(.cellular) == true)
        precondition(lanParams.prohibitedInterfaceTypes?.contains(.other) == true)
        precondition(lanParams.requiredLocalEndpoint == .hostPort(host: "192.168.1.42", port: .any))

        let vpnParams = NWParameters.udp
        precondition(MobileLAN.bind(vpnParams, to: targetEndpoint, route: hotelVpnRoute!))
        precondition(vpnParams.includePeerToPeer == false)
        precondition(vpnParams.prohibitedInterfaceTypes == nil)
        precondition(vpnParams.requiredLocalEndpoint == .hostPort(host: "192.168.2.5", port: .any))

        precondition(MobileLAN.suggestedSubnetCIDR(for: "192.168.2.5") == "192.168.2.0/24")
        precondition(MobileLAN.suggestedSubnetCIDR(for: "100.64.10.2") == "100.64.10.0/24")
        precondition(MobileLAN.suggestedSubnetCIDR(for: "8.8.8.8") == nil)

        let ascii = (32...126).map { String(UnicodeScalar($0)!) }
        let mapped = ascii.compactMap { MacKey.translate($0)?.first?.packet(down: true) }
        precondition(Set(mapped).count == 95)
        precondition(MacKey.translate("A!") == [MacKey(code: 0, flags: 1<<17), MacKey(code: 18, flags: 1<<17)])
        let chord = MacKey.translate("cv", modifiers: MacKey.command)!
        precondition(chord[0].packet(down: true) == Data([4,0,8,0,0,0,0,0,16,0,0]))
        precondition(chord[0].packet(down: false) == Data([5,0,8,0,0,0,0,0,16,0,0]))
        precondition(chord[1].flags == 0)
        precondition(MacKey.translate("\r\n\t ")?.map(\.code) == [36,48,49])
        precondition(MacKey.translate("x🙂") == nil && MacKey.translate(String(repeating: "a", count: 33)) == nil)

        // Viewport zoom/pan transform, clamping, and coordinate mapping checks
        let portrait = ViewportTransform(
            viewportSize: CGSize(width: 393, height: 852),
            contentSize: CGSize(width: 2560, height: 1440)
        )
        precondition(portrait.viewportToNormalized(CGPoint(x: 200, y: 10)) == nil)
        let centerNorm = portrait.viewportToNormalized(CGPoint(x: 196.5, y: 426))!
        precondition(abs(centerNorm.x - 0.5) < 1e-4 && abs(centerNorm.y - 0.5) < 1e-4)
        let anchor = CGPoint(x: 260, y: 420)
        let anchorBefore = portrait.viewportToNormalized(anchor)!
        // At 2.5x on portrait iPhone, X overflows (stays anchored) while Y still fits (clamps to 0).
        let zoomed = portrait.zooming(to: 2.5, around: anchor)
        let anchorAfter = zoomed.viewportToNormalized(anchor)!
        precondition(abs(anchorAfter.x - anchorBefore.x) < 1e-4 && abs(zoomed.pan.y) < 1e-4)
        // At 4.5x both axes overflow, so both X and Y stay strictly anchored under the pinch centroid.
        let deepZoomed = portrait.zooming(to: 4.5, around: anchor)
        let deepAnchorAfter = deepZoomed.viewportToNormalized(anchor)!
        precondition(abs(deepAnchorAfter.x - anchorBefore.x) < 1e-4 && abs(deepAnchorAfter.y - anchorBefore.y) < 1e-4)
        let clampedPan = deepZoomed.panning(by: CGPoint(x: 5000, y: -5000))
        precondition(abs(clampedPan.pan.x - clampedPan.maxPan.x) < 1e-4 && abs(clampedPan.pan.y + clampedPan.maxPan.y) < 1e-4)
        precondition(Pairing.mouseMove(x: 0.5, y: 0.25).count == 17)
        precondition(Pairing.scroll(deltaX: 2, deltaY: -4, x: 0.5, y: 0.5, phase: Pairing.ScrollPhase.changed).count == 36)

        // Deserialized LocalCastPacket.payload is a zero-copy Data slice starting at headerSize (13)
        let heartbeatWire = LocalCastPacket(
            type: .heartbeat,
            sequenceNumber: 1,
            timestamp: 1_700_000_000,
            payload: Data([0x01, 0x01])
        ).serialize()
        let heartbeatPacket = LocalCastPacket.deserialize(heartbeatWire)!
        precondition(heartbeatPacket.payload.startIndex == LocalCastPacket.headerSize)
        precondition(Pairing.parseHeartbeat(heartbeatPacket.payload) == Pairing.HeartbeatStatus(fastLAN: true, controlEnabled: true))

        print("Pairing, subnet, VPN, Bonjour, search, keyboard and viewport tests passed")
    }
}
