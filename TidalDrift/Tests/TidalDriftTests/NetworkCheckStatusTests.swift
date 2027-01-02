import AppKit
import Network
import XCTest
@testable import TidalDrift

final class NetworkCheckStatusTests: XCTestCase {
    private let home = TrustedNetwork(gateway: "192.168.1.1", mac: "02:03:04:05:06:07", mask: "255.255.255.0",
                                      vpn: nil, name: "Home Wi-Fi")
    private var route: MetalRoute { MetalRoute(network: home, source: "192.168.1.20", interface: "en0") }

    private func link(_ subnetRoute: NetworkCheckLink.SubnetRoute = .direct) -> NetworkCheckLink {
        NetworkCheckLink(interface: "en0", kind: .wifi, address: "192.168.1.20", mask: "255.255.255.0",
                         gateway: "192.168.1.1", gatewayResolved: true, subnetRoute: subnetRoute)
    }

    private func trusted() -> NetworkCheckInput {
        var input = NetworkCheckInput()
        input.trustedRoute = route
        input.hasDetectedLAN = true
        input.inspection = NetworkCheckInspection(links: [link()])
        input.advertisementFailureWarning = "advert failed"
        return input
    }

    func testHealthyTrustedNetworkShowsNothing() {
        var input = trusted()
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [])
        input.isHosting = true
        input.isAdvertisementRegistered = true
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [])
    }

    func testNoStatusBeforeFirstInspection() {
        XCTAssertEqual(NetworkCheckStatus.evaluate(NetworkCheckInput()), [])
    }

    func testBlockedNetworkReasons() {
        var input = NetworkCheckInput(inspection: NetworkCheckInspection())
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [.noLAN])

        input.inspection = NetworkCheckInspection(links: [link()])
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [.gatewayNotFound(vpnActive: false)])

        input.inspection?.tunnelCarriesDefaultRoute = true
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [.gatewayNotFound(vpnActive: true)])

        input.inspection = NetworkCheckInspection(links: [link(.tunnel("utun4"))])
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [.subnetThroughTunnel(interface: "utun4")])
    }

    func testTunnelWarningOnTrustedLANButNotOnOptInVPNRoute() {
        var input = trusted()
        input.inspection = NetworkCheckInspection(links: [link(.tunnel("utun4"))])
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [.subnetThroughTunnel(interface: "utun4")])
        input.trustedRoute = MetalRoute(network: home, source: "10.8.0.2", interface: "utun4")
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [])
    }

    func testTunnelOnSecondaryLinkIsReported() {
        let secondary = NetworkCheckLink(interface: "en1", kind: .wifi, address: "10.0.0.8", mask: "255.255.255.0",
                                         subnetRoute: .tunnel("utun4"))
        var input = NetworkCheckInput(inspection: NetworkCheckInspection(links: [link(), secondary]))
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [.subnetThroughTunnel(interface: "utun4")])
        input.hasDetectedLAN = true
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [.subnetThroughTunnel(interface: "utun4")])
        input.inspection = NetworkCheckInspection(links: [link()])
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [])
    }

    func testPausedHostingNamesNetworkAndHidesDuplicateTrustError() {
        var input = NetworkCheckInput(isRecoveringHosting: true, inspection: NetworkCheckInspection())
        input.waitingNetworkName = NetworkCheckStatus.waitingName(suspended: route, saved: [home])
        input.hostingError = "Connection failed: LocalCast is blocked on this network. Trust this network."
        let statuses = NetworkCheckStatus.evaluate(input)
        XCTAssertEqual(statuses, [.waitingForNetwork(name: "Home Wi-Fi"), .noLAN])
        XCTAssertEqual(statuses.first?.title, "Paused, waiting for Home Wi-Fi")

        var resuming = trusted()
        resuming.isRecoveringHosting = true
        XCTAssertEqual(NetworkCheckStatus.evaluate(resuming), [.resuming(name: "Home Wi-Fi")])
    }

    func testWaitingNameFallbacks() {
        let office = TrustedNetwork(gateway: "10.0.0.1", mac: "02:00:00:00:00:01", mask: "255.255.255.0")
        XCTAssertNil(NetworkCheckStatus.waitingName(suspended: nil, saved: []))
        XCTAssertEqual(NetworkCheckStatus.waitingName(suspended: nil, saved: [office]), "10.0.0.1")
        XCTAssertEqual(NetworkCheckStatus.waitingName(suspended: nil, saved: [home, office]),
                       "Home Wi-Fi or another trusted network")
        var renamed = home
        renamed.name = "Studio"
        XCTAssertEqual(NetworkCheckStatus.waitingName(suspended: route, saved: [renamed]), "Studio")
    }

    func testHostingError() {
        var input = trusted()
        input.hostingError = "UDP listener did not become ready."
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [.hostingError("UDP listener did not become ready.")])
        input.hostingError = "  "
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [])
    }

    func testBonjourFailureWaitsOutRegistration() {
        var input = trusted()
        input.isHosting = true
        input.unregisteredDuration = 3
        XCTAssertEqual(NetworkCheckBonjourState(input), .registering)
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [])

        input.unregisteredDuration = NetworkCheckBonjourState.failureThreshold
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [.bonjourFailed])

        input.unregisteredDuration = 0
        input.hostingError = "advert failed"
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [.bonjourFailed])

        input.isHosting = false
        XCTAssertEqual(NetworkCheckBonjourState(input), .off)
        XCTAssertEqual(NetworkCheckStatus.evaluate(input), [])
    }

    func testEveryConditionHasDistinctText() {
        let all: [NetworkCheckStatus] = [.noLAN, .gatewayNotFound(vpnActive: false), .subnetThroughTunnel(interface: "utun1"),
                                         .waitingForNetwork(name: "Home"), .resuming(name: "Home"),
                                         .hostingError("Broken"), .bonjourFailed]
        XCTAssertEqual(Set(all.map(\.title)).count, all.count)
        XCTAssertEqual(Set(all.map(\.detail)).count, all.count)
        XCTAssertEqual(Set(all.map(\.code)).count, all.count)
        for status in all {
            XCTAssertNotNil(NSImage(systemSymbolName: status.symbol, accessibilityDescription: nil), status.symbol)
        }
    }

    // MARK: Header address

    func testHeaderPrefersTrustedAddress() {
        let available = [DeviceNetworkAddress(address: "10.0.0.5", kind: .ethernet),
                         DeviceNetworkAddress(address: "192.168.1.20", kind: .wifi),
                         DeviceNetworkAddress(address: "100.64.0.2", kind: .other)]
        XCTAssertEqual(NetworkCheckAddress.preferred(trusted: "192.168.1.20", available: available), "192.168.1.20")
        XCTAssertEqual(NetworkCheckAddress.preferred(trusted: nil, available: available), "10.0.0.5")
        XCTAssertEqual(NetworkCheckAddress.preferred(trusted: "192.168.9.9", available: available), "10.0.0.5")
        XCTAssertEqual(NetworkCheckAddress.preferred(trusted: nil, available: [available[2]]), NetworkCheckAddress.unknown)
    }

    func testHeaderAddressCopies() {
        XCTAssertTrue(NetworkCheckAddress.isCopyable("192.168.1.20"))
        XCTAssertFalse(NetworkCheckAddress.isCopyable(NetworkCheckAddress.unknown))
        let pasteboard = NSPasteboard(name: .init("NetworkCheckStatusTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(MenuBarStatusClipboard.copy("192.168.1.20", to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "192.168.1.20")
    }

    // MARK: Alerts

    func testAlertActionsMatchTheError() {
        func actions(_ error: Error, _ context: MenuBarStatusAlertContext = .localCast) -> [MenuBarStatusAlertAction] {
            MenuBarStatusAlertPolicy.actions(for: error, context: context)
        }
        XCTAssertEqual(actions(LocalCastError.connectionFailed("LocalCast is blocked on this network. Trust this network.")),
                       [.settings(.security), .networkCheck])
        XCTAssertEqual(actions(LocalCastError.connectionFailed("No eligible Metal address. Check the network scope in Security settings.")),
                       [.settings(.security), .networkCheck])
        XCTAssertEqual(actions(LocalCastError.connectionFailed("Set a Metal Streaming password in Security settings."), .hosting),
                       [.settings(.security), .networkCheck])
        XCTAssertEqual(actions(LocalCastError.connectionFailed("Set a host password first."), .hosting), [.settings(.security)])
        XCTAssertEqual(actions(LocalCastError.connectionFailed("UDP listener did not become ready on port 5904."), .hosting),
                       [.networkCheck])
        XCTAssertEqual(actions(LocalCastError.permissionDenied(.screenCapture), .hosting), [.permissions])
        XCTAssertEqual(actions(LocalCastError.encoderInitializationFailed, .hosting), [.settings(.streaming)])
        XCTAssertEqual(actions(ConnectionResolver.ResolutionError.timeout), [.networkCheck])
        XCTAssertEqual(actions(ConnectionError.timeout, .otherService), [.networkCheck])
        XCTAssertEqual(actions(ConnectionError.authenticationFailed, .otherService), [.deviceDetails])
        XCTAssertEqual(actions(POSIXError(.EHOSTUNREACH)), [.networkCheck])
    }

    // MARK: Permission probe

    func testPermissionProbeStates() {
        var state = NetworkCheckProbeState()
        XCTAssertEqual(state.result, .unknown)
        state.apply(.ready)
        XCTAssertFalse(state.isConclusive, "A browser can be ready before macOS reports a denial")
        XCTAssertEqual(state.result, .allowed)
        state.sawService = true
        XCTAssertTrue(state.isConclusive)
        state.apply(.waiting(.dns(-65570)))
        XCTAssertTrue(state.isConclusive)
        XCTAssertEqual(state.result, .denied)
        state.apply(.waiting(.posix(.ENETDOWN)))
        XCTAssertEqual(state.result, .unknown)
        state.apply(.failed(.posix(.EIO)))
        XCTAssertEqual(state.result, .unknown)
    }

    @MainActor
    func testPermissionProbeFinishesAndHonorsCancellation() async {
        let task = Task { @MainActor in await NetworkCheckPermissionProbe().run() }
        task.cancel()
        let result = await task.value
        XCTAssertNotEqual(result, .checking)
    }
}
