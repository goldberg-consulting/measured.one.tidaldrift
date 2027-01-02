import XCTest
import Network

final class RoutePolicyTests: XCTestCase {
    private static let shareAlphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"

    private func iface(_ name: String, _ ip: String, _ mask: String = "255.255.255.255") -> MobileLAN.Interface {
        MobileLAN.Interface(name: name, address: MobileLAN.parseIPv4(ip)!, mask: MobileLAN.parseIPv4(mask)!)
    }

    override func tearDown() {
        MobileLAN.clearLANPreferences()
        super.tearDown()
    }

    func testPeerBeaconIdentitySurvivesMergingWithStreamingRecords() throws {
        let beacon = Discovery.Record(name: "Studio", address: "192.168.1.5", type: "_tidaldrift._tcp",
                                      ready: false, peerId: " Peer-Studio ")
        let stream = Discovery.Record(name: "Studio Stream", address: "192.168.1.5", type: "_tidaldrift-cast._udp",
                                      ready: true)
        let mac = try XCTUnwrap(Discovery.computers([stream, beacon]).first)
        XCTAssertEqual(mac.peerId, "peer-studio")
        XCTAssertTrue(mac.ready)
        XCTAssertNil(Discovery.computers([stream]).first?.peerId)
    }

    // MARK: - AC1: Same-subnet LAN addresses ranked before VPN-routed ones

    func testEvaluateAndComputersRankSameSubnetLANBeforeVPN() throws {
        let homeWifi = iface("en0", "192.168.1.42", "255.255.255.0")
        let vpn = iface("utun4", "10.8.0.2", "255.255.255.0")
        let interfaces = [homeWifi, vpn]

        let candidate = Discovery.RawCandidate(
            name: "Studio",
            type: "_tidaldrift-cast._udp",
            ready: true,
            hostName: "Studio.local.",
            peerId: "peer-1",
            candidateAddresses: ["10.8.0.9", "192.168.1.16"]
        )
        let evaluated = Discovery.evaluate(candidates: [candidate], interfaces: interfaces)
        XCTAssertTrue(evaluated.offSubnetHosts.isEmpty)
        let record = try XCTUnwrap(evaluated.records.first)
        XCTAssertEqual(record.address, "192.168.1.16")
        XCTAssertEqual(record.addresses, ["192.168.1.16", "10.8.0.9"])

        // Multi-service merge also orders same-subnet LAN ahead of VPN addresses.
        let vpnCast = Discovery.Record(
            name: "Studio", address: "10.8.0.9", type: "_tidaldrift-cast._udp",
            ready: true, hostName: "Studio.local.", addresses: ["10.8.0.9"]
        )
        let lanRFB = Discovery.Record(
            name: "Studio", address: "192.168.1.16", type: "_rfb._tcp",
            ready: false, hostName: "Studio.local.", addresses: ["192.168.1.16"]
        )
        let merged = try XCTUnwrap(Discovery.computers([vpnCast, lanRFB]) { ip in
            MobileLAN.routeRank(for: ip, interfaces: interfaces) ?? Int.max
        }.first)
        XCTAssertEqual(merged.address, "192.168.1.16")
        XCTAssertEqual(merged.allAddresses, ["192.168.1.16", "10.8.0.9"])
        XCTAssertTrue(merged.services.contains("LocalCast"))
    }

    func testOverlappingSameSubnetLANStillRanksAheadOfOffSubnetVPN() throws {
        let homeWifi = iface("en0", "192.168.1.42", "255.255.255.0")
        let vpn = iface("utun4", "10.8.0.2", "255.255.255.0")
        let interfaces = [homeWifi, vpn]
        let routedToVPN: (UInt32) -> UInt32? = { _ in vpn.address }

        let candidate = Discovery.RawCandidate(
            name: "Studio",
            type: "_tidaldrift-cast._udp",
            ready: true,
            candidateAddresses: ["10.9.0.5", "192.168.1.16"]
        )
        let evaluated = Discovery.evaluate(
            candidates: [candidate],
            interfaces: interfaces,
            routedSource: routedToVPN
        )
        let record = try XCTUnwrap(evaluated.records.first)
        XCTAssertEqual(record.address, "192.168.1.16")
        XCTAssertEqual(record.addresses, ["192.168.1.16", "10.9.0.5"])
    }

    // MARK: - AC2: LAN change re-evaluation and bounded retries

    func testLANChangeReEvaluatesPreviouslyFilteredOffSubnetCandidates() throws {
        let hotelWifi = iface("en0", "172.20.10.3", "255.255.255.0")
        let homeWifi = iface("en0", "192.168.1.42", "255.255.255.0")
        let candidate = Discovery.RawCandidate(
            name: "Home Mac",
            type: "_tidaldrift-cast._udp",
            ready: true,
            candidateAddresses: ["192.168.1.16"]
        )

        let before = Discovery.evaluate(candidates: [candidate], interfaces: [hotelWifi])
        XCTAssertTrue(before.records.isEmpty)
        XCTAssertEqual(before.offSubnetHosts, ["Home Mac"])

        let after = Discovery.evaluate(candidates: [candidate], interfaces: [homeWifi])
        XCTAssertTrue(after.offSubnetHosts.isEmpty)
        XCTAssertEqual(after.records.count, 1)
        XCTAssertEqual(after.records.first?.address, "192.168.1.16")
    }

    func testRetryStateIsBoundedAndResets() {
        var retry = Discovery.RetryState()
        let key = Discovery.Key(name: "Studio", type: "_tidaldrift-cast._udp.")
        XCTAssertEqual(retry.nextDelay(for: key), 1.0)
        XCTAssertEqual(retry.nextDelay(for: key), 2.0)
        XCTAssertEqual(retry.nextDelay(for: key), 4.0)
        XCTAssertNil(retry.nextDelay(for: key))
        XCTAssertEqual(retry.attemptCount(for: key), 3)

        retry.reset(for: key)
        XCTAssertEqual(retry.attemptCount(for: key), 0)
        XCTAssertEqual(retry.nextDelay(for: key), 1.0)

        retry.resetAll()
        XCTAssertEqual(retry.attemptCount(for: key), 0)
    }

    // MARK: - AC3: VPN banner and setup-card visibility policy

    func testVPNBannerHiddenWhenWiFiUpAndLocalMacsVisible() {
        let state = Discovery.vpnBannerState(vpnAddress: "192.168.2.5", hasLAN: true, hasLocalMacs: true)
        XCTAssertEqual(state, .hidden)
    }

    func testVPNBannerSuggestsLocalNetworkSettingWhenVPNUpAndNothingFound() {
        let state = Discovery.vpnBannerState(vpnAddress: "192.168.2.5", hasLAN: true, hasLocalMacs: false)
        XCTAssertEqual(state, .suggestLocalNetworkSetting(vpnAddress: "192.168.2.5", suggestedCIDR: nil))

        let cellularState = Discovery.vpnBannerState(vpnAddress: "192.168.2.5", hasLAN: false, hasLocalMacs: false)
        XCTAssertEqual(cellularState, .suggestLocalNetworkSetting(vpnAddress: "192.168.2.5", suggestedCIDR: nil))
    }

    func testVPNBannerHiddenWhenNoVPN() {
        XCTAssertEqual(Discovery.vpnBannerState(vpnAddress: nil, hasLAN: true, hasLocalMacs: false), .hidden)
    }

    func testSetupCardStaysVisibleWhenVPNActiveAndNoMacsFound() {
        XCTAssertTrue(Discovery.shouldShowSetupCard(discoveredHostCount: 0, hasIssue: false, query: ""))
        XCTAssertFalse(Discovery.shouldShowSetupCard(discoveredHostCount: 1, hasIssue: false, query: ""))
        XCTAssertFalse(Discovery.shouldShowSetupCard(discoveredHostCount: 0, hasIssue: true, query: ""))
        XCTAssertFalse(Discovery.shouldShowSetupCard(discoveredHostCount: 0, hasIssue: false, query: "mac"))
    }

    // MARK: - AC4: Known non-VPN kernel route never fabricates a VPN route

    func testKnownNonVPNKernelRouteRejectsOffSubnetPrivateAddress() {
        let hotelWifi = iface("en0", "172.20.10.3", "255.255.255.0")
        let cellular = iface("pdp_ip0", "10.120.5.9", "255.255.255.0")
        let vpn = iface("utun4", "192.168.2.5")

        // Kernel says traffic to 192.168.1.16 leaves over Wi-Fi (not the VPN tunnel): must reject.
        XCTAssertNil(
            MobileLAN.route(for: "192.168.1.16", interfaces: [hotelWifi, vpn], routedSource: hotelWifi.address)
        )
        // Kernel says traffic leaves over cellular (not VPN): must reject.
        XCTAssertNil(
            MobileLAN.route(for: "192.168.1.16", interfaces: [cellular, vpn], routedSource: cellular.address)
        )
        // Unknown kernel route (nil) preserves Compatibility fallback for cross-subnet VPN.
        XCTAssertEqual(
            MobileLAN.route(for: "192.168.1.16", interfaces: [hotelWifi, vpn], routedSource: nil),
            MobileLAN.Route(kind: .vpn, interface: "utun4", source: "192.168.2.5")
        )
        // Known VPN kernel route selects that exact VPN tunnel.
        XCTAssertEqual(
            MobileLAN.route(for: "192.168.1.16", interfaces: [hotelWifi, vpn], routedSource: vpn.address),
            MobileLAN.Route(kind: .vpn, interface: "utun4", source: "192.168.2.5")
        )
    }

    // MARK: - AC5: Per-address LAN override honored by route lookup and UDP bind

    func testConnectOverWiFiOverrideHonoredByRouteAndUDPBind() {
        let homeWifi = iface("en0", "192.168.1.42", "255.255.255.0")
        let vpn = iface("utun4", "192.168.2.5")
        let interfaces = [homeWifi, vpn]
        let endpoint = NWEndpoint.hostPort(host: "192.168.1.16", port: 5904)

        XCTAssertTrue(
            MobileLAN.hasOverlappingLANRoute(for: "192.168.1.16", interfaces: interfaces, routedSource: vpn.address)
        )
        XCTAssertFalse(
            MobileLAN.hasOverlappingLANRoute(for: "10.0.0.9", interfaces: interfaces, routedSource: vpn.address)
        )

        // Default: kernel routes through VPN.
        let defaultRoute = MobileLAN.route(for: "192.168.1.16", interfaces: interfaces, routedSource: vpn.address)
        XCTAssertEqual(defaultRoute, MobileLAN.Route(kind: .vpn, interface: "utun4", source: "192.168.2.5"))

        let defaultParams = NWParameters.udp
        XCTAssertTrue(MobileLAN.bind(defaultParams, to: endpoint, interfaces: interfaces, routedSource: vpn.address))
        XCTAssertEqual(defaultParams.requiredLocalEndpoint, .hostPort(host: "192.168.2.5", port: .any))
        XCTAssertNil(defaultParams.prohibitedInterfaceTypes)

        // User chooses Connect over Wi-Fi: both route(for:) and bind(_:to:) switch to direct LAN.
        MobileLAN.setPreferLAN(true, for: "192.168.1.16")
        XCTAssertTrue(MobileLAN.prefersLAN(for: "192.168.1.16"))

        let preferredRoute = MobileLAN.route(
            for: "192.168.1.16",
            interfaces: interfaces,
            routedSource: vpn.address,
            preferLAN: MobileLAN.prefersLAN(for: "192.168.1.16")
        )
        XCTAssertEqual(preferredRoute, MobileLAN.Route(kind: .lan, interface: "en0", source: "192.168.1.42"))

        let lanParams = NWParameters.udp
        XCTAssertTrue(MobileLAN.bind(lanParams, to: endpoint, interfaces: interfaces, routedSource: vpn.address))
        XCTAssertEqual(lanParams.requiredLocalEndpoint, .hostPort(host: "192.168.1.42", port: .any))
        XCTAssertEqual(lanParams.prohibitedInterfaceTypes?.contains(.cellular), true)
        XCTAssertEqual(lanParams.prohibitedInterfaceTypes?.contains(.other), true)

        // Off-subnet target still cannot fabricate a LAN route even if preferLAN is set.
        MobileLAN.setPreferLAN(true, for: "10.0.0.9")
        XCTAssertEqual(
            MobileLAN.route(for: "10.0.0.9", interfaces: interfaces, routedSource: vpn.address, preferLAN: true),
            MobileLAN.Route(kind: .vpn, interface: "utun4", source: "192.168.2.5")
        )
    }

    // MARK: - AC6: Mid-session route changes produce clear reasons

    func testRouteChangeReasonCoversLossKindInterfaceAndSourceChanges() {
        let lanEn0 = MobileLAN.Route(kind: .lan, interface: "en0", source: "192.168.1.42")
        let lanEn1 = MobileLAN.Route(kind: .lan, interface: "en1", source: "192.168.1.42")
        let lanNewIP = MobileLAN.Route(kind: .lan, interface: "en0", source: "192.168.1.99")
        let vpnUtun4 = MobileLAN.Route(kind: .vpn, interface: "utun4", source: "192.168.2.5")
        let vpnUtun5 = MobileLAN.Route(kind: .vpn, interface: "utun5", source: "192.168.2.5")

        XCTAssertNil(MobileLAN.routeChangeReason(from: lanEn0, to: lanEn0))
        XCTAssertNil(MobileLAN.routeChangeReason(from: vpnUtun4, to: vpnUtun4))

        XCTAssertNotNil(MobileLAN.routeChangeReason(from: lanEn0, to: nil))
        XCTAssertEqual(MobileLAN.routeChangeReason(from: vpnUtun4, to: nil)?.contains("VPN"), true)
        XCTAssertEqual(MobileLAN.routeChangeReason(from: lanEn0, to: vpnUtun4)?.contains("VPN"), true)
        XCTAssertEqual(MobileLAN.routeChangeReason(from: vpnUtun4, to: lanEn0)?.contains("local network"), true)
        XCTAssertEqual(MobileLAN.routeChangeReason(from: lanEn0, to: lanEn1)?.contains("en0"), true)
        XCTAssertEqual(MobileLAN.routeChangeReason(from: lanEn0, to: lanEn1)?.contains("en1"), true)
        XCTAssertEqual(MobileLAN.routeChangeReason(from: vpnUtun4, to: vpnUtun5)?.contains("utun5"), true)
        XCTAssertEqual(MobileLAN.routeChangeReason(from: lanEn0, to: lanNewIP)?.contains("address"), true)
    }

    // MARK: - AC7: Share My Screen LAN targets, blocking reasons, and VPN rejection

    func testLANShareTargetsListOnlyLANMacsAndPickLANIP() {
        let lanRoute = MobileLAN.Route(kind: .lan, interface: "en0", source: "192.168.1.42")
        let vpnRoute = MobileLAN.Route(kind: .vpn, interface: "utun4", source: "10.8.0.2")

        let localMac = Discovery.Mac(
            name: "Studio",
            address: "10.8.0.9",
            ready: true,
            allAddresses: ["10.8.0.9", "192.168.1.16"]
        )
        let vpnOnlyMac = Discovery.Mac(
            name: "Remote Office",
            address: "10.8.0.15",
            ready: true,
            allAddresses: ["10.8.0.15"]
        )

        let targets = Discovery.lanShareTargets(from: [localMac, vpnOnlyMac]) { ip in
            switch ip {
            case "192.168.1.16": return lanRoute
            case "10.8.0.9", "10.8.0.15": return vpnRoute
            default: return nil
            }
        }
        XCTAssertEqual(targets, [Discovery.ShareTarget(id: "192.168.1.16", name: "Studio", address: "192.168.1.16")])
    }

    func testShareBlockingReasonExplainsDisabledStatesAndRejectsVPNWithoutEchoingCode() {
        let lanRoute = MobileLAN.Route(kind: .lan, interface: "en0", source: "192.168.1.42")
        let vpnRoute = MobileLAN.Route(kind: .vpn, interface: "utun4", source: "10.8.0.2")
        let validCode = "ABCDEFGHJKLM"

        XCTAssertNotNil(
            MobileLAN.shareBlockingReason(address: "", code: validCode, route: nil, alphabet: Self.shareAlphabet)
        )
        XCTAssertNotNil(
            MobileLAN.shareBlockingReason(address: "not-an-ip", code: validCode, route: nil, alphabet: Self.shareAlphabet)
        )
        XCTAssertEqual(
            MobileLAN.shareBlockingReason(address: "8.8.8.8", code: validCode, route: nil, alphabet: Self.shareAlphabet)?
                .contains("local network"),
            true
        )
        XCTAssertNotNil(
            MobileLAN.shareBlockingReason(address: "192.168.99.5", code: validCode, route: nil, alphabet: Self.shareAlphabet)
        )

        let vpnReason = MobileLAN.shareBlockingReason(
            address: "192.168.1.16",
            code: validCode,
            route: vpnRoute,
            alphabet: Self.shareAlphabet
        )
        XCTAssertEqual(vpnReason?.contains("VPN"), true)
        XCTAssertEqual(vpnReason?.contains(validCode), false)

        let shortCodeReason = MobileLAN.shareBlockingReason(
            address: "192.168.1.16",
            code: "ABCD",
            route: lanRoute,
            alphabet: Self.shareAlphabet
        )
        XCTAssertEqual(shortCodeReason?.contains("4/12"), true)
        XCTAssertEqual(shortCodeReason?.contains("ABCD"), false)

        let badCharReason = MobileLAN.shareBlockingReason(
            address: "192.168.1.16",
            code: "ABCDEFGHJKL0",
            route: lanRoute,
            alphabet: Self.shareAlphabet
        )
        XCTAssertNotNil(badCharReason)
        XCTAssertEqual(badCharReason?.contains("ABCDEFGHJKL0"), false)

        XCTAssertNil(
            MobileLAN.shareBlockingReason(
                address: "192.168.1.16",
                code: validCode,
                route: lanRoute,
                alphabet: Self.shareAlphabet
            )
        )
    }
}
