import XCTest
import Network
@testable import TidalDrift

final class TrustedNetworksTests: XCTestCase {
    let home = TrustedNetwork(gateway: "192.168.1.1", mac: "02:03:04:05:06:07",
                              mask: "255.255.255.0", vpn: "192.168.55.0/24")

    func testGatewayMustMatchOnSameInterface() {
        let table = "default 192.168.1.1 UGScg en0"
        let arp = "\n192.168.1.1 2:3:4:5:6:7 UHLWIir en0 1200"
        XCTAssertEqual(NetworkInventory.gateways(table: table + arp).first?.2, home.mac)
        XCTAssertTrue(NetworkInventory.gateways(table: table + arp.replacingOccurrences(of: "en0", with: "en1")).isEmpty)
        XCTAssertTrue(NetworkInventory.gateways(table: table).isEmpty)
    }

    func testHomeAndHotelWithSameAddresses() throws {
        let link = MetalRoute(network: home, source: "192.168.1.20", interface: "en0")
        let inventory = NetworkInventory(home: [link])
        XCTAssertNil(inventory.select([]))
        let hotel = TrustedNetwork(gateway: home.gateway, mac: "02:aa:bb:cc:dd:ee", mask: home.mask)
        XCTAssertNil(inventory.select([hotel]))
        let route = try XCTUnwrap(inventory.select([home]))
        XCTAssertTrue(route.allows("192.168.1.100"))
        XCTAssertTrue(route.allows("192.168.55.2"))
        XCTAssertFalse(route.allows("192.168.3.2"))
        XCTAssertFalse(route.allows("100.64.0.1"))
        let params = NWParameters.udp
        route.bind(params, listener: true, port: 5904)
        XCTAssertEqual(params.requiredLocalEndpoint, .hostPort(host: "192.168.1.20", port: 5904))
    }

    func testTunnelNeedsMatchingAddressAndGatewayRoute() throws {
        var state = NetworkInventory(tunnels: ["utun5": "192.168.55.8"])
        XCTAssertNil(state.select([home]))
        state.routes[home.gateway] = "utun6"
        XCTAssertNil(state.select([home]))
        state.routes[home.gateway] = "utun5"
        let route = try XCTUnwrap(state.select([home]))
        XCTAssertTrue(route.allows("192.168.1.5"))
        XCTAssertFalse(route.allows("192.168.55.7"))
        XCTAssertFalse(route.allows("10.0.0.1"))
        state.tunnels["utun5"] = "10.0.0.2"
        XCTAssertNil(state.select([home]))
    }

    func testVPNValidation() {
        for value in ["192.168.1.0/24", "192.168.0.0/16", "10.0.0.1/24", "0.0.0.0/0", "8.8.8.0/24", "10.0.0.0/33", "169.254.1.0/24", "100.63.0.0/24", "100.128.0.0/24", ""] {
            XCTAssertFalse(home.acceptsVPN(value), value)
        }
        XCTAssertTrue(home.acceptsVPN("10.1.2.3/32"))
        XCTAssertTrue(home.acceptsVPN("192.168.2.0/24"))
        XCTAssertTrue(home.acceptsVPN(" 192.168.2.0/24 "))
        XCTAssertTrue(home.acceptsVPN("100.64.1.0/24"))
        XCTAssertTrue(home.acceptsVPN("100.64.0.0/16"))
    }

    func testHostListenerAcceptsRoutedWiFimanVPNPeersWhenConfigured() throws {
        let teleportNetwork = TrustedNetwork(
            gateway: home.gateway, mac: home.mac, mask: home.mask, vpn: "192.168.2.0/24"
        )
        let lanOnlyNetwork = TrustedNetwork(
            gateway: home.gateway, mac: home.mac, mask: home.mask, vpn: nil
        )
        let cgnatNetwork = TrustedNetwork(
            gateway: home.gateway, mac: home.mac, mask: home.mask, vpn: "100.64.1.0/24"
        )

        let vpnRoute = MetalRoute(network: teleportNetwork, source: "192.168.1.16", interface: "en15")
        XCTAssertTrue(vpnRoute.allows("192.168.1.63"))
        XCTAssertTrue(vpnRoute.allows("192.168.2.5"))
        XCTAssertFalse(vpnRoute.allows("192.168.3.5"))
        XCTAssertFalse(vpnRoute.allows("8.8.8.8"))

        let vpnParams = NWParameters.udp
        vpnRoute.bind(vpnParams, listener: true, port: 5904)
        XCTAssertFalse(vpnParams.acceptLocalOnly)
        XCTAssertFalse(vpnParams.includePeerToPeer)
        XCTAssertTrue(vpnParams.prohibitedInterfaceTypes?.contains(.other) == true)
        XCTAssertTrue(vpnParams.prohibitedInterfaceTypes?.contains(.cellular) == true)
        XCTAssertEqual(vpnParams.requiredLocalEndpoint, .hostPort(host: "192.168.1.16", port: 5904))

        let lanOnlyRoute = MetalRoute(network: lanOnlyNetwork, source: "192.168.1.16", interface: "en15")
        XCTAssertFalse(lanOnlyRoute.allows("192.168.2.5"))
        let lanParams = NWParameters.udp
        lanOnlyRoute.bind(lanParams, listener: true, port: 5904)
        XCTAssertTrue(lanParams.acceptLocalOnly)

        let cgnatRoute = MetalRoute(network: cgnatNetwork, source: "192.168.1.16", interface: "en15")
        XCTAssertTrue(cgnatRoute.allows("100.64.1.42"))
        XCTAssertFalse(cgnatRoute.allows("100.64.2.42"))
    }

    func testLocalGatewayDetection() throws {
        guard ProcessInfo.processInfo.environment["TD_CHECK_LAN"] == "1" else { throw XCTSkip("Requires a physical LAN") }
        let inventory = NetworkInventory.read([], routingTable: ProcessInfo.processInfo.environment["TD_LAN_FIXTURE"])
        XCTAssertFalse(inventory.home.isEmpty)
        XCTAssertNil(inventory.select([]))
        XCTAssertNotNil(inventory.select(inventory.home.map(\.network)))
    }

    @MainActor
    func testNamedTrustSurvivesReloadAndForget() throws {
        let suite = "trust-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func reload() -> TrustedNetworks {
            TrustedNetworks(defaults: defaults, monitorChanges: false)
        }
        var profile = home
        profile.name = "Home"
        reload().save(profile)
        let saved = reload()
        XCTAssertEqual(saved.saved.first?.displayName, "Home")
        let link = MetalRoute(network: home, source: "192.168.1.5", interface: "en0")
        XCTAssertEqual(NetworkInventory(home: [link]).select(saved.saved)?.network, profile)
        saved.save(profile, remove: true)
        XCTAssertTrue(reload().saved.isEmpty)
    }

    func testSharedGatewayCombinesEthernetAndMultipleWiFiNames() throws {
        let lan = TrustedNetwork(gateway: home.gateway, mac: home.mac, mask: home.mask)
        var state = NetworkInventory()
        state.home = ["en15", "en0", "en2", "en3"].map {
            MetalRoute(network: lan, source: "192.168.1.20", interface: $0)
        }
        state.wifiInterfaces = ["en0", "en2", "en3"]
        state.ssids = ["en0": "Studio", "en2": "Office", "en3": "Studio"]
        XCTAssertEqual(state.networks.count, 1)
        let choice = try XCTUnwrap(state.networks.first)
        XCTAssertEqual(choice.names, ["Studio", "Office"])
        XCTAssertEqual(choice.media, "Wi-Fi + Ethernet")
        let profile = try XCTUnwrap(state.profileForTrust(choice, saved: []))
        XCTAssertEqual(profile.name, "Studio")
        XCTAssertNil(state.profileForTrust(choice, saved: [profile]))
        XCTAssertEqual(state.select([profile])?.interface, "en15")
    }

    func testRepeatedSSIDCannotGrantTrustToAnotherGateway() throws {
        let other = TrustedNetwork(gateway: home.gateway, mac: "02:aa:bb:cc:dd:ee", mask: home.mask)
        var state = NetworkInventory()
        state.wifiInterfaces = ["en0", "en1"]
        state.ssids = ["en0": "Studio", "en1": "Studio"]
        state.home = [.init(network: home, source: "192.168.1.20", interface: "en0"),
                      .init(network: other, source: "192.168.1.21", interface: "en1")]
        XCTAssertEqual(state.networks.count, 2)
        let choice = try XCTUnwrap(state.networks.first)
        state.home.removeFirst()
        XCTAssertNil(state.profileForTrust(choice, saved: []))
        XCTAssertNil(state.select([choice.profile]))
    }

    func testHiddenSSIDAndWiredFallback() throws {
        var state = NetworkInventory()
        state.home = [.init(network: home, source: "192.168.1.20", interface: "en0")]
        XCTAssertEqual(state.networks.first?.title, "Ethernet · 192.168.1.1")
        state.wifiInterfaces = ["en0"]
        let hidden = try XCTUnwrap(state.networks.first)
        XCTAssertEqual(hidden.title, "Wi-Fi · 192.168.1.1")
        XCTAssertNil(hidden.profile.name)
        state.ssids = ["en0": "Studio"]
        XCTAssertNil(state.profileForTrust(hidden, saved: []))
    }

    func testMultiHomedTrustedGatewayCollectsAllTrustedSourcesAndExcludesUntrusted() throws {
        let lanOnly = TrustedNetwork(gateway: home.gateway, mac: home.mac, mask: home.mask)
        let untrusted = TrustedNetwork(gateway: home.gateway, mac: "02:aa:bb:cc:dd:ee", mask: home.mask)
        var state = NetworkInventory()
        state.home = [
            .init(network: lanOnly, source: "192.168.1.16", interface: "en15"),
            .init(network: untrusted, source: "192.168.1.99", interface: "en7"),
            .init(network: lanOnly, source: "192.168.1.63", interface: "en0"),
            .init(network: lanOnly, source: "192.168.1.63", interface: "en2")
        ]
        let route = try XCTUnwrap(state.select([lanOnly]))
        XCTAssertEqual(route.source, "192.168.1.16")
        XCTAssertEqual(route.interface, "en15")
        XCTAssertEqual(route.listenerSources, ["192.168.1.16", "192.168.1.63"])
        XCTAssertFalse(route.listenerSources.contains("192.168.1.99"))

        let secondaryParams = NWParameters.udp
        route.bind(secondaryParams, listener: true, port: 5904, source: "192.168.1.63")
        XCTAssertEqual(secondaryParams.requiredLocalEndpoint, .hostPort(host: "192.168.1.63", port: 5904))
        XCTAssertTrue(secondaryParams.acceptLocalOnly)
        XCTAssertTrue(secondaryParams.prohibitedInterfaceTypes?.contains(.other) == true)
        XCTAssertTrue(secondaryParams.prohibitedInterfaceTypes?.contains(.cellular) == true)
    }

    func testTunnelRouteUsesSingleListenerSource() throws {
        var state = NetworkInventory(tunnels: ["utun5": "192.168.55.8"])
        state.routes[home.gateway] = "utun5"
        let route = try XCTUnwrap(state.select([home]))
        XCTAssertEqual(route.listenerSources, ["192.168.55.8"])
    }

    @MainActor
    func testTransientOfflineSuspendsAndRestoresWhenSameTrustedRouteReturns() throws {
        let suite = "trust-offline-restore-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var changes: [TrustedNetworks.TrustChange] = []
        let manager = TrustedNetworks(
            defaults: defaults,
            monitorChanges: false,
            updateGlobalTrust: false,
            onTrustChange: { changes.append($0) }
        )
        manager.save(home)

        let homeInventory = NetworkInventory(home: [
            MetalRoute(network: home, source: "192.168.1.20", interface: "en0")
        ])
        XCTAssertEqual(manager.apply(inventory: homeInventory), .unchanged)
        XCTAssertNotNil(manager.active)
        XCTAssertNil(manager.suspendedRoute)

        // Lid close / early wake: no LAN gateway (even if a VPN utun exists).
        let offline = NetworkInventory(home: [], tunnels: ["utun4": "100.64.0.1"])
        XCTAssertTrue(offline.isOffline)
        XCTAssertEqual(manager.apply(inventory: offline), .temporarilyOffline)
        XCTAssertNil(manager.active)
        XCTAssertEqual(manager.suspendedRoute?.network, home)

        // Repeated offline polls stay quiet while Wi-Fi reassociates.
        XCTAssertEqual(manager.apply(inventory: NetworkInventory()), .unchanged)

        // Trusted LAN returns (even with a new DHCP IP on the same gateway MAC).
        let restoredInventory = NetworkInventory(home: [
            MetalRoute(network: home, source: "192.168.1.44", interface: "en0")
        ])
        XCTAssertEqual(manager.apply(inventory: restoredInventory), .trustedRestored)
        XCTAssertEqual(manager.active?.source, "192.168.1.44")
        XCTAssertNil(manager.suspendedRoute)
        XCTAssertEqual(changes, [.temporarilyOffline, .trustedRestored])
    }

    @MainActor
    func testUntrustedNetworkRevokesTrustImmediatelyAndAfterOffline() throws {
        let suite = "trust-untrusted-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var changes: [TrustedNetworks.TrustChange] = []
        let manager = TrustedNetworks(
            defaults: defaults,
            monitorChanges: false,
            updateGlobalTrust: false,
            onTrustChange: { changes.append($0) }
        )
        manager.save(home)

        let hotel = TrustedNetwork(gateway: "192.168.1.1", mac: "02:aa:bb:cc:dd:ee", mask: "255.255.255.0")
        let homeInventory = NetworkInventory(home: [MetalRoute(network: home, source: "192.168.1.20", interface: "en0")])
        let hotelInventory = NetworkInventory(home: [MetalRoute(network: hotel, source: "192.168.1.88", interface: "en0")])

        // Direct switch to an untrusted gateway revokes immediately.
        manager.apply(inventory: homeInventory)
        XCTAssertFalse(hotelInventory.isOffline)
        XCTAssertEqual(manager.apply(inventory: hotelInventory), .trustRevoked)
        XCTAssertNil(manager.active)
        XCTAssertNil(manager.suspendedRoute)

        // Sleep on home -> wake on untrusted hotel revokes pending restore.
        manager.apply(inventory: homeInventory)
        XCTAssertEqual(manager.apply(inventory: NetworkInventory()), .temporarilyOffline)
        XCTAssertNotNil(manager.suspendedRoute)
        XCTAssertEqual(manager.apply(inventory: hotelInventory), .trustRevoked)
        XCTAssertNil(manager.suspendedRoute)
        XCTAssertEqual(changes, [.trustRevoked, .temporarilyOffline, .trustRevoked])
    }

    @MainActor
    func testExplicitForgetWhileOfflineRevokesPendingRestore() throws {
        let suite = "trust-forget-offline-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var changes: [TrustedNetworks.TrustChange] = []
        let manager = TrustedNetworks(
            defaults: defaults,
            monitorChanges: false,
            updateGlobalTrust: false,
            onTrustChange: { changes.append($0) }
        )
        manager.save(home)
        manager.apply(inventory: NetworkInventory(home: [MetalRoute(network: home, source: "192.168.1.20", interface: "en0")]))
        XCTAssertEqual(manager.apply(inventory: NetworkInventory()), .temporarilyOffline)

        manager.save(home, remove: true)
        XCTAssertNil(manager.suspendedRoute)
        XCTAssertEqual(changes, [.temporarilyOffline, .trustRevoked])
    }

    @MainActor
    func testRenamingLiveOrSuspendedTrustDoesNotRevokeIt() throws {
        let suite = "trust-rename-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let previousTrust = MetalTrust.shared.current
        defer { MetalTrust.shared.update(previousTrust) }
        var changes: [TrustedNetworks.TrustChange] = []
        let manager = TrustedNetworks(defaults: defaults, monitorChanges: false) {
            changes.append($0)
        }
        var namedHome = home
        namedHome.name = "Home"
        manager.save(namedHome)
        let link = MetalRoute(network: home, source: "192.168.1.20", interface: "en0")
        let inventory = NetworkInventory(home: [link])
        manager.apply(inventory: inventory)
        // MobileReceiver compares its captured snapshot against current trust.
        let liveSnapshot = try XCTUnwrap(MetalTrust.shared.current)

        manager.rename(home, to: "  Studio  ")
        XCTAssertEqual(manager.active?.network.displayName, "Studio")
        XCTAssertEqual(manager.active?.listenerSources, link.listenerSources)
        XCTAssertEqual(manager.active?.network.vpn, home.vpn)
        XCTAssertEqual(manager.apply(inventory: inventory), .unchanged)
        XCTAssertEqual(MetalTrust.shared.current, liveSnapshot)
        XCTAssertTrue(changes.isEmpty)
        let reloaded = TrustedNetworks(defaults: defaults, monitorChanges: false, updateGlobalTrust: false)
        XCTAssertEqual(reloaded.saved.first?.displayName, "Studio")

        manager.apply(inventory: NetworkInventory())
        manager.rename(home, to: "Office")
        XCTAssertEqual(manager.suspendedRoute?.network.displayName, "Office")
        XCTAssertEqual(manager.apply(inventory: inventory), .trustedRestored)
        XCTAssertEqual(changes, [.temporarilyOffline, .trustedRestored])

        var edited = try XCTUnwrap(manager.saved.first)
        edited.vpn = nil
        manager.save(edited)
        XCTAssertNil(manager.active)
        XCTAssertNil(MetalTrust.shared.current)
        XCTAssertEqual(changes.last, .trustRevoked)
        manager.save(edited, remove: true)
        manager.rename(edited, to: "Not trusted again")
        XCTAssertTrue(manager.saved.isEmpty)
    }
}
