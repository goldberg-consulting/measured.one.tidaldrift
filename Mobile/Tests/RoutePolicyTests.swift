import XCTest
import Network

final class RoutePolicyTests: XCTestCase {
    private static let shareAlphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"

    private func iface(_ name: String, _ ip: String, _ mask: String = "255.255.255.255") -> MobileLAN.Interface {
        MobileLAN.Interface(name: name, address: MobileLAN.parseIPv4(ip)!, mask: MobileLAN.parseIPv4(mask)!)
    }

    override func tearDown() {
        MobileLAN.clearLANOverrides()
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
            type: "_tidaldrift._tcp",
            ready: false,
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
        let vpnPeer = Discovery.Record(
            name: "Studio", address: "10.8.0.9", type: "_tidaldrift._tcp",
            ready: false, hostName: "Studio.local.", addresses: ["10.8.0.9"]
        )
        let lanRFB = Discovery.Record(
            name: "Studio", address: "192.168.1.16", type: "_rfb._tcp",
            ready: false, hostName: "Studio.local.", addresses: ["192.168.1.16"]
        )
        let merged = try XCTUnwrap(Discovery.computers([vpnPeer, lanRFB]) { ip in
            MobileLAN.routeRank(for: ip, interfaces: interfaces) ?? Int.max
        }.first)
        XCTAssertEqual(merged.address, "192.168.1.16")
        XCTAssertEqual(merged.allAddresses, ["192.168.1.16", "10.8.0.9"])
        XCTAssertTrue(merged.services.contains("TidalDrift"))
    }

    func testOverlappingSameSubnetLANStillRanksAheadOfOffSubnetVPN() throws {
        let homeWifi = iface("en0", "192.168.1.42", "255.255.255.0")
        let vpn = iface("utun4", "10.8.0.2", "255.255.255.0")
        let interfaces = [homeWifi, vpn]
        let routedToVPN: (UInt32) -> UInt32? = { _ in vpn.address }

        let candidate = Discovery.RawCandidate(
            name: "Studio",
            type: "_tidaldrift._tcp",
            ready: false,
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

    func testReadyLocalCastCardUsesAdvertisedListenerAddress() throws {
        let wifi = iface("en0", "192.168.1.42", "255.255.255.0")
        let vpn = iface("utun4", "10.8.0.2", "255.255.255.0")
        let castKey = Discovery.Key(name: "Studio", type: "_tidaldrift-cast._udp")
        let peerKey = Discovery.Key(name: "Studio", type: "_tidaldrift._tcp")

        func card(_ store: Discovery.CandidateStore, _ interfaces: [MobileLAN.Interface]) throws -> Discovery.Mac {
            let records = Discovery.evaluate(candidates: store.allCandidates, interfaces: interfaces).records
            let cards = Discovery.computers(records) { ip in
                MobileLAN.routeRank(for: ip, interfaces: interfaces) ?? Int.max
            }
            XCTAssertEqual(cards.count, 1)
            return try XCTUnwrap(cards.first)
        }

        // Tunnel-hosted Mac whose LAN address is also resolved over Bonjour.
        let tunnelTXT = ["ip": "10.8.0.9", "auth": "1", "peerId": "peer-1"]
        var resolved = Discovery.CandidateStore()
        resolved.applyResolution(key: castKey, hostName: "Studio.local.", port: 5904,
                                 resolvedAddresses: ["192.168.1.16"], txt: tunnelTXT)
        let tunneled = try card(resolved, [wifi, vpn])
        XCTAssertTrue(tunneled.ready)
        XCTAssertEqual(tunneled.address, "10.8.0.9")
        XCTAssertEqual(tunneled.allAddresses, ["10.8.0.9", "192.168.1.16"])
        // Sharing still finds the LAN address.
        let shareTargets = Discovery.lanShareTargets(from: [tunneled]) {
            MobileLAN.sharingRoute(for: $0, interfaces: [wifi, vpn])
        }
        XCTAssertEqual(shareTargets.map(\.address), ["192.168.1.16"])

        // The same holds when the LAN address comes from another service before resolution.
        var merged = Discovery.CandidateStore()
        merged.applyTXT(key: castKey, txt: tunnelTXT)
        merged.applyTXT(key: peerKey, txt: ["ip": "192.168.1.16", "addrs": "192.168.1.16|wifi", "peerId": "peer-1"])
        let mergedCard = try card(merged, [wifi, vpn])
        XCTAssertTrue(mergedCard.ready)
        XCTAssertEqual(mergedCard.address, "10.8.0.9")
        XCTAssertEqual(mergedCard.allAddresses, ["10.8.0.9", "192.168.1.16"])

        // Without a route to the listener, the LAN address is not offered as ready for LocalCast.
        let unreachable = try card(resolved, [wifi])
        XCTAssertEqual(unreachable.address, "192.168.1.16")
        XCTAssertFalse(unreachable.ready)

        // A normal multi-homed host keeps its advertised LAN address first.
        var normal = Discovery.CandidateStore()
        normal.applyResolution(key: castKey, hostName: "Studio.local.", port: 5904,
                               resolvedAddresses: ["192.168.1.63"],
                               txt: ["ip": "192.168.1.16", "auth": "1", "peerId": "peer-1"])
        normal.applyTXT(key: peerKey, txt: ["ip": "10.8.0.9", "addrs": "10.8.0.9|vpn,192.168.1.63|wifi", "peerId": "peer-1"])
        let normalCard = try card(normal, [wifi, vpn])
        XCTAssertTrue(normalCard.ready)
        XCTAssertEqual(normalCard.allAddresses, ["192.168.1.16", "192.168.1.63", "10.8.0.9"])

        // A LocalCast ad that is not ready, or names no listener, keeps LAN-first ranking.
        var idle = Discovery.CandidateStore()
        idle.applyResolution(key: castKey, hostName: "Studio.local.", port: 5904,
                             resolvedAddresses: ["192.168.1.16"], txt: ["ip": "10.8.0.9", "auth": "0"])
        XCTAssertEqual(try card(idle, [wifi, vpn]).allAddresses, ["192.168.1.16", "10.8.0.9"])
        var unknown = Discovery.CandidateStore()
        unknown.applyResolution(key: castKey, hostName: "Studio.local.", port: 5904,
                                resolvedAddresses: ["10.8.0.9", "192.168.1.16"], txt: ["auth": "1"])
        let unknownCard = try card(unknown, [wifi, vpn])
        XCTAssertTrue(unknownCard.ready)
        XCTAssertEqual(unknownCard.allAddresses, ["192.168.1.16", "10.8.0.9"])
    }

    // MARK: - AC2: LAN change re-evaluation, TXT freshness, and bounded retries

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

    func testCandidateStoreReplacesWithdrawnTXTAddressesAndTracksLiveResolutionsSeparately() throws {
        let homeWifi = iface("en0", "192.168.1.42", "255.255.255.0")
        let remoteWifi = iface("en0", "192.168.9.42", "255.255.255.0")
        let vpn = iface("utun4", "10.8.0.2", "255.255.255.0")
        let key = Discovery.Key(name: "Studio", type: "_tidaldrift-cast._udp")

        var store = Discovery.CandidateStore()
        store.applyTXT(key: key, txt: ["ip": "192.168.1.16", "auth": "1"])
        XCTAssertEqual(store.entries[key]?.txtAddresses, ["192.168.1.16"])

        // Replace .1.16 with .9.16 on the same service key: stale .1.16 MUST NOT remain.
        store.applyTXT(key: key, txt: ["ip": "192.168.9.16", "auth": "1"])
        XCTAssertEqual(store.entries[key]?.txtAddresses, ["192.168.9.16"])

        // On 192.168.1.0/24 without VPN, withdrawn .1.16 is NOT published; .9.16 is off-subnet.
        let onOldLAN = Discovery.evaluate(candidates: store.allCandidates, interfaces: [homeWifi])
        XCTAssertTrue(onOldLAN.records.isEmpty)
        XCTAssertEqual(onOldLAN.offSubnetHosts, ["Studio"])

        // On 192.168.1.0/24 with VPN, withdrawn .1.16 cannot outrank the valid VPN address .9.16.
        let onOldLANWithVPN = Discovery.evaluate(
            candidates: store.allCandidates,
            interfaces: [homeWifi, vpn],
            routedSource: { _ in vpn.address }
        )
        XCTAssertEqual(onOldLANWithVPN.records.first?.address, "192.168.9.16")
        XCTAssertEqual(onOldLANWithVPN.records.first?.addresses, ["192.168.9.16"])

        // When Wi-Fi switches to 192.168.9.0/24, re-evaluation surfaces .9.16 on LAN.
        let onNewLAN = Discovery.evaluate(candidates: store.allCandidates, interfaces: [remoteWifi])
        XCTAssertEqual(onNewLAN.records.first?.address, "192.168.9.16")
        XCTAssertTrue(onNewLAN.offSubnetHosts.isEmpty)

        // Empty TXT withdraws an unresolved service completely.
        store.applyTXT(key: key, txt: [:])
        XCTAssertTrue(store.entries.isEmpty)

        // Independently live NetService resolution survives TXT replacement and clearTXT.
        store.applyResolution(
            key: key,
            hostName: "Studio.local.",
            port: 5904,
            resolvedAddresses: ["192.168.1.63"],
            txt: ["ip": "192.168.1.16", "auth": "1"]
        )
        XCTAssertEqual(store.entries[key]?.rawCandidate.candidateAddresses, ["192.168.1.16", "192.168.1.63"])

        store.applyTXT(key: key, txt: ["ip": "192.168.9.16", "auth": "1"])
        XCTAssertEqual(store.entries[key]?.rawCandidate.candidateAddresses, ["192.168.9.16", "192.168.1.63"])

        store.clearTXT(for: key)
        XCTAssertEqual(store.entries[key]?.rawCandidate.candidateAddresses, ["192.168.1.63"])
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

    // MARK: - AC5: Scoped Connect over Wi-Fi override honored by session & UDP bind, never leaks

    func testScopedConnectOverWiFiOverrideDoesNotLeakAcrossNetworksOrManualVPN() throws {
        let homeWifi = iface("en0", "192.168.1.42", "255.255.255.0")
        let overlappingHotelWifi = iface("en0", "192.168.1.67", "255.255.255.0")
        let vpn = iface("utun4", "192.168.2.5")
        let homeInterfaces = [homeWifi, vpn]
        let hotelInterfaces = [overlappingHotelWifi, vpn]
        let endpoint = NWEndpoint.hostPort(host: "192.168.1.16", port: 5904)

        XCTAssertTrue(
            MobileLAN.hasOverlappingLANRoute(for: "192.168.1.16", interfaces: homeInterfaces, routedSource: vpn.address)
        )
        XCTAssertFalse(
            MobileLAN.hasOverlappingLANRoute(for: "10.0.0.9", interfaces: homeInterfaces, routedSource: vpn.address)
        )

        // Default: kernel routes through VPN.
        let defaultParams = NWParameters.udp
        XCTAssertTrue(MobileLAN.bind(defaultParams, to: endpoint, interfaces: homeInterfaces, routedSource: vpn.address))
        XCTAssertEqual(defaultParams.requiredLocalEndpoint, .hostPort(host: "192.168.2.5", port: .any))
        XCTAssertNil(defaultParams.prohibitedInterfaceTypes)

        // Active scoped override on home Wi-Fi: both route lookup and UDP bind use en0 192.168.1.42.
        let token = try XCTUnwrap(
            MobileLAN.beginLANOverride(for: "192.168.1.16", interfaces: homeInterfaces, routedSource: vpn.address)
        )
        XCTAssertTrue(MobileLAN.hasActiveLANOverride(for: "192.168.1.16", interfaces: homeInterfaces))
        let lanParams = NWParameters.udp
        XCTAssertTrue(MobileLAN.bind(lanParams, to: endpoint, interfaces: homeInterfaces, routedSource: vpn.address))
        XCTAssertEqual(lanParams.requiredLocalEndpoint, .hostPort(host: "192.168.1.42", port: .any))
        XCTAssertEqual(lanParams.prohibitedInterfaceTypes?.contains(.cellular), true)
        XCTAssertEqual(lanParams.prohibitedInterfaceTypes?.contains(.other), true)

        // Switching to another overlapping 192.168.1.0/24 network (.67) immediately invalidates
        // the pinned home override. Until the session ends, a reopened UDP socket is refused.
        XCTAssertFalse(MobileLAN.hasActiveLANOverride(for: "192.168.1.16", interfaces: hotelInterfaces))
        let staleParams = NWParameters.udp
        XCTAssertFalse(MobileLAN.bind(staleParams, to: endpoint, interfaces: hotelInterfaces, routedSource: vpn.address))
        XCTAssertNil(staleParams.requiredLocalEndpoint)

        // Ending the session token restores VPN even back on the original home Wi-Fi for a later
        // manual VPN connection with no discovered Bonjour card.
        MobileLAN.endLANOverride(token)
        XCTAssertFalse(MobileLAN.hasActiveLANOverride(for: "192.168.1.16", interfaces: homeInterfaces))
        let manualAfterEnd = NWParameters.udp
        XCTAssertTrue(MobileLAN.bind(manualAfterEnd, to: endpoint, interfaces: homeInterfaces, routedSource: vpn.address))
        XCTAssertEqual(manualAfterEnd.requiredLocalEndpoint, .hostPort(host: "192.168.2.5", port: .any))
        XCTAssertNil(manualAfterEnd.prohibitedInterfaceTypes)

        // Manual/recent VPN traffic on the hotel network uses utun4, NOT the hotel LAN.
        let hotelParams = NWParameters.udp
        XCTAssertTrue(MobileLAN.bind(hotelParams, to: endpoint, interfaces: hotelInterfaces, routedSource: vpn.address))
        XCTAssertEqual(hotelParams.requiredLocalEndpoint, .hostPort(host: "192.168.2.5", port: .any))
        XCTAssertNil(hotelParams.prohibitedInterfaceTypes)

        // Off-subnet target cannot register a LAN override at all.
        XCTAssertNil(MobileLAN.beginLANOverride(for: "10.0.0.9", interfaces: homeInterfaces, routedSource: vpn.address))
    }

    private func startSession(
        _ choice: MobileLAN.RouteChoice, _ ip: String, _ interfaces: [MobileLAN.Interface], via routed: UInt32
    ) throws -> (route: MobileLAN.Route, token: MobileLAN.LANOverrideToken?) {
        let started = choice.startSession(for: ip, interfaces: interfaces, routedSource: routed)
        guard case .ready(let route, let token) = started else {
            XCTFail("Expected a route, got \(started)")
            throw CocoaError(.featureUnsupported)
        }
        return (route, token)
    }

    func testFallbackAndChangePasswordRetriesKeepConnectOverWiFiChoice() throws {
        let homeWifi = iface("en0", "192.168.1.42", "255.255.255.0")
        let vpn = iface("utun4", "192.168.2.5")
        let interfaces = [homeWifi, vpn]
        let ip = "192.168.1.16"
        let lan = MobileLAN.Route(kind: .lan, interface: "en0", source: "192.168.1.42")
        let tunnel = MobileLAN.Route(kind: .vpn, interface: "utun4", source: "192.168.2.5")
        let endpoint = NWEndpoint.hostPort(host: "192.168.1.16", port: 5904)
        let card = Discovery.Mac(name: "Studio", address: ip, ready: true, screenSharingReady: true,
                                 screenSharingPort: 5901, services: ["LocalCast"], allAddresses: [ip])

        let choice = MobileLAN.RouteChoice.overWiFi(for: ip, interfaces: interfaces, routedSource: vpn.address)
        XCTAssertEqual(choice.route(for: ip, interfaces: interfaces, routedSource: vpn.address), lan)
        // Opening and cancelling the sheet leaves no override behind.
        XCTAssertFalse(MobileLAN.hasActiveLANOverride(for: ip, interfaces: interfaces))

        // The first attempt fails and releases its override before any retry is offered.
        let first = try startSession(choice, ip, interfaces, via: vpn.address)
        XCTAssertEqual(first.route, lan)
        MobileLAN.endLANOverride(try XCTUnwrap(first.token))

        let fallback = Discovery.screenSharingFallback(
            address: ip, hostName: "Studio", routeChoice: choice, hosts: [card], savedPort: nil
        )
        XCTAssertTrue(fallback.usesScreenSharing)
        XCTAssertEqual(fallback.port, 5901)
        XCTAssertFalse(fallback.replacingPassword)
        let undiscoveredFallback = Discovery.screenSharingFallback(
            address: ip, hostName: "Studio", routeChoice: choice, hosts: [], savedPort: 5902
        )
        XCTAssertEqual(undiscoveredFallback.port, 5902)
        let changeLocalCast = Discovery.changePassword(
            address: ip, hostName: "Studio", usesScreenSharing: false, port: 5904, routeChoice: choice, hosts: [card]
        )
        XCTAssertFalse(changeLocalCast.usesScreenSharing)
        XCTAssertTrue(changeLocalCast.replacingPassword)
        // A second retry in the same chain keeps the choice too.
        let changeFallback = Discovery.changePassword(
            address: fallback.target.address, hostName: "Studio", usesScreenSharing: true, port: fallback.port,
            routeChoice: fallback.routeChoice, hosts: [card]
        )
        XCTAssertEqual(changeFallback.port, 5901)

        for retry in [fallback, undiscoveredFallback, changeLocalCast, changeFallback] {
            XCTAssertEqual(retry.target.address, ip)
            XCTAssertEqual(retry.routeChoice, choice)
            XCTAssertEqual(retry.routeChoice.route(for: ip, interfaces: interfaces, routedSource: vpn.address), lan)
            let retried = try startSession(retry.routeChoice, retry.target.address, interfaces, via: vpn.address)
            XCTAssertEqual(retried.route, lan)
            let params = NWParameters.udp
            XCTAssertTrue(MobileLAN.bind(params, to: endpoint, interfaces: interfaces, routedSource: vpn.address))
            XCTAssertEqual(params.requiredLocalEndpoint, .hostPort(host: "192.168.1.42", port: .any))
            MobileLAN.endLANOverride(try XCTUnwrap(retried.token))
        }

        // If discovery now prefers another address for the same Mac, the Wi-Fi retry stays put.
        let moved = Discovery.Mac(name: "Studio", address: "10.8.0.9", ready: true, screenSharingReady: true,
                                  allAddresses: ["10.8.0.9", ip], peerId: "peer-1")
        let pinned = Discovery.screenSharingFallback(
            address: ip, hostName: "Studio", routeChoice: choice, hosts: [moved], savedPort: nil
        )
        XCTAssertEqual(pinned.target.address, ip)
        XCTAssertEqual(pinned.target.peerId, "peer-1")
        XCTAssertNil(choice.route(for: "10.8.0.9", interfaces: interfaces, routedSource: vpn.address))

        // A later independent connection, and its own retries, use the default VPN route.
        let fresh = try startSession(.automatic, ip, interfaces, via: vpn.address)
        XCTAssertEqual(fresh.route, tunnel)
        XCTAssertNil(fresh.token)
        let freshFallback = Discovery.screenSharingFallback(
            address: ip, hostName: "Studio", routeChoice: .automatic, hosts: [card], savedPort: nil
        )
        let freshChange = Discovery.changePassword(
            address: ip, hostName: "Studio", usesScreenSharing: false, port: 5904, routeChoice: .automatic, hosts: [card]
        )
        for retry in [freshFallback, freshChange] {
            XCTAssertEqual(retry.routeChoice, .automatic)
            XCTAssertEqual(try startSession(retry.routeChoice, ip, interfaces, via: vpn.address).route, tunnel)
        }
    }

    func testWiFiRetryFailsClosedAfterLeavingTheChosenNetwork() {
        let homeWifi = iface("en0", "192.168.1.42", "255.255.255.0")
        let vpn = iface("utun4", "192.168.2.5")
        let ip = "192.168.1.16"
        let choice = MobileLAN.RouteChoice.overWiFi(for: ip, interfaces: [homeWifi, vpn], routedSource: vpn.address)
        let retry = Discovery.screenSharingFallback(
            address: ip, hostName: "Studio", routeChoice: choice, hosts: [], savedPort: nil
        )
        let unavailable = MobileLAN.SessionRoute.unavailable("Local Wi-Fi route to \(ip) is no longer available.")

        let changedNetworks: [[MobileLAN.Interface]] = [
            [vpn],
            [iface("en0", "192.168.1.67", "255.255.255.0"), vpn],
            [iface("en1", "192.168.1.42", "255.255.255.0"), vpn],
            [iface("en0", "172.20.10.3", "255.255.255.0"), vpn]
        ]
        for interfaces in changedNetworks {
            XCTAssertTrue(retry.routeChoice.prefersLAN)
            XCTAssertNil(retry.routeChoice.route(for: ip, interfaces: interfaces, routedSource: vpn.address))
            XCTAssertEqual(
                retry.routeChoice.startSession(for: ip, interfaces: interfaces, routedSource: vpn.address),
                unavailable
            )
            XCTAssertFalse(MobileLAN.hasActiveLANOverride(for: ip, interfaces: interfaces))
        }

        // Losing Wi-Fi between opening the menu and tapping it also fails closed.
        let late = MobileLAN.RouteChoice.overWiFi(for: ip, interfaces: [vpn], routedSource: vpn.address)
        XCTAssertTrue(late.prefersLAN)
        XCTAssertEqual(late.startSession(for: ip, interfaces: [homeWifi, vpn], routedSource: vpn.address), unavailable)
    }

    // MARK: - AC6: Mid-session route changes & indeterminate kernel probe tolerance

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

    func testRouteMonitorToleratesTransientUnknownProbeAndFailsImmediatelyOnConfirmedChangeOrLoss() {
        let homeWifi = iface("en0", "192.168.1.42", "255.255.255.0")
        let utun3 = iface("utun3", "10.8.0.2")
        let utun4 = iface("utun4", "192.168.2.5")

        // 1. Overlapping LAN + VPN: VPN -> unknown -> VPN stays alive (no false switch to LAN).
        let vpnRoute = MobileLAN.Route(kind: .vpn, interface: "utun4", source: "192.168.2.5")
        var overlapMonitor = MobileLAN.RouteMonitor(initialRoute: vpnRoute, maxConsecutiveIndeterminate: 3)
        XCTAssertNil(overlapMonitor.evaluate(for: "192.168.1.16", interfaces: [homeWifi, utun4], routedSource: utun4.address))
        XCTAssertNil(overlapMonitor.evaluate(for: "192.168.1.16", interfaces: [homeWifi, utun4], routedSource: nil))
        XCTAssertEqual(overlapMonitor.consecutiveIndeterminate, 1)
        XCTAssertNil(overlapMonitor.evaluate(for: "192.168.1.16", interfaces: [homeWifi, utun4], routedSource: utun4.address))
        XCTAssertEqual(overlapMonitor.consecutiveIndeterminate, 0)

        // Confirmed switch from VPN to LAN fails immediately on sample 1.
        let switchReason = overlapMonitor.evaluate(
            for: "192.168.1.16",
            interfaces: [homeWifi, utun4],
            routedSource: homeWifi.address
        )
        XCTAssertEqual(switchReason?.contains("local network"), true)

        // 2. Two tunnels: utun3 -> unknown -> utun3 does NOT falsely switch to utun4.
        let tunnel3Route = MobileLAN.Route(kind: .vpn, interface: "utun3", source: "10.8.0.2")
        var dualTunnelMonitor = MobileLAN.RouteMonitor(initialRoute: tunnel3Route, maxConsecutiveIndeterminate: 3)
        XCTAssertNil(dualTunnelMonitor.evaluate(for: "192.168.9.16", interfaces: [utun4, utun3], routedSource: utun3.address))
        XCTAssertNil(dualTunnelMonitor.evaluate(for: "192.168.9.16", interfaces: [utun4, utun3], routedSource: nil))
        XCTAssertNil(dualTunnelMonitor.evaluate(for: "192.168.9.16", interfaces: [utun4, utun3], routedSource: utun3.address))

        // Confirmed switch from utun3 to utun4 fails immediately on sample 1.
        let tunnelSwitch = dualTunnelMonitor.evaluate(
            for: "192.168.9.16",
            interfaces: [utun4, utun3],
            routedSource: utun4.address
        )
        XCTAssertEqual(tunnelSwitch?.contains("utun4"), true)

        // 3. Actual interface disappearance fails immediately even when routedSource is nil.
        var lossMonitor = MobileLAN.RouteMonitor(initialRoute: vpnRoute, maxConsecutiveIndeterminate: 3)
        let lossReason = lossMonitor.evaluate(for: "192.168.1.16", interfaces: [homeWifi], routedSource: nil)
        XCTAssertNotNil(lossReason)

        // 4. Sustained consecutive unknown probes fail after maxConsecutiveIndeterminate.
        var sustainedMonitor = MobileLAN.RouteMonitor(initialRoute: vpnRoute, maxConsecutiveIndeterminate: 3)
        XCTAssertNil(sustainedMonitor.evaluate(for: "192.168.1.16", interfaces: [homeWifi, utun4], routedSource: nil))
        XCTAssertNil(sustainedMonitor.evaluate(for: "192.168.1.16", interfaces: [homeWifi, utun4], routedSource: nil))
        let sustainedFailure = sustainedMonitor.evaluate(for: "192.168.1.16", interfaces: [homeWifi, utun4], routedSource: nil)
        XCTAssertEqual(sustainedFailure?.contains("VPN"), true)

        // 5. Plain LAN with no active VPN stays unchanged even when kernel probe returns nil.
        let lanRoute = MobileLAN.Route(kind: .lan, interface: "en0", source: "192.168.1.42")
        var plainLANMonitor = MobileLAN.RouteMonitor(initialRoute: lanRoute, maxConsecutiveIndeterminate: 3)
        for _ in 0..<5 {
            XCTAssertNil(plainLANMonitor.evaluate(for: "192.168.1.16", interfaces: [homeWifi], routedSource: nil))
        }
    }

    // MARK: - AC7: Share My Screen LAN targets, blocking reasons, and ReplayKit parity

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

    func testSharingRouteIgnoresViewerLANOverrideForReplayKitParity() throws {
        let homeWifi = iface("en0", "192.168.1.42", "255.255.255.0")
        let vpn = iface("utun4", "192.168.2.5")
        let interfaces = [homeWifi, vpn]
        let mac = Discovery.Mac(name: "Studio", address: "192.168.1.16", ready: true, allAddresses: ["192.168.1.16"])

        // Simulate an active viewer Wi-Fi override in the main app process.
        let token = try XCTUnwrap(
            MobileLAN.beginLANOverride(for: "192.168.1.16", interfaces: interfaces, routedSource: vpn.address)
        )
        defer { MobileLAN.endLANOverride(token) }

        let appSharingRoute = MobileLAN.sharingRoute(for: "192.168.1.16", interfaces: interfaces, routedSource: vpn.address)
        XCTAssertEqual(appSharingRoute, MobileLAN.Route(kind: .vpn, interface: "utun4", source: "192.168.2.5"))

        // Picker and preflight both reject the VPN-claimed target before a ticket can be saved.
        let targets = Discovery.lanShareTargets(from: [mac]) { ip in
            MobileLAN.sharingRoute(for: ip, interfaces: interfaces, routedSource: vpn.address)
        }
        XCTAssertTrue(targets.isEmpty)
        let appReason = MobileLAN.shareBlockingReason(
            address: "192.168.1.16",
            code: "ABCDEFGHJKLM",
            route: appSharingRoute,
            alphabet: Self.shareAlphabet
        )
        XCTAssertEqual(appReason?.contains("VPN"), true)

        // Fresh ReplayKit extension process (no viewer overrides) sees the exact same VPN route.
        MobileLAN.clearLANOverrides()
        let extensionSharingRoute = MobileLAN.sharingRoute(
            for: "192.168.1.16",
            interfaces: interfaces,
            routedSource: vpn.address
        )
        XCTAssertEqual(extensionSharingRoute, appSharingRoute)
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
