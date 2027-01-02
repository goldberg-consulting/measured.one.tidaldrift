import XCTest
@testable import TidalDrift

final class LocalDirectRouteTests: XCTestCase {
    private let nativeRoute = """
       route to: 192.168.4.0
    destination: 192.168.4.0
           mask: 255.255.254.0
      interface: en7
          flags: <UP,DONE,CLONING,STATIC>
    """
    private let homeARP = "? (192.168.4.1) at 2:3:4:5:6:7 on en7 ifscope [ethernet]"
    private let noExactRoute = "destination: default"

    private func route(
        interface: String = "en7", mac: String = "02:03:04:05:06:07",
        source: String = "192.168.5.20", mask: String = "255.255.254.0", gateway: String = "192.168.4.1"
    ) -> MetalRoute {
        .init(network: .init(gateway: gateway, mac: mac, mask: mask), source: source, interface: interface)
    }

    func testHomeConfigUsesRealMaskAndRejectsUnsafeInputs() throws {
        let home = try XCTUnwrap(LocalDirectRouteService.HomeNetwork(route: route()))
        XCTAssertEqual(home.subnetCIDR, "192.168.4.0/23")
        XCTAssertEqual(home.hexMask, "0xfffffe00")
        for invalid in [
            route(interface: "utun4"), route(interface: "en7;"), route(mac: ""),
            route(mac: "01:03:04:05:06:07"), route(mac: "00:00:00:00:00:00"),
            route(mask: "255.255.253.0"), route(mask: "255.0.0.0"),
            route(gateway: "192.168.6.1"), route(gateway: "192.168.4.0"),
            route(gateway: "192.168.4.1\n"), route(source: "192.168.5.255")
        ] {
            XCTAssertNil(LocalDirectRouteService.HomeNetwork(route: invalid))
        }
    }

    func testDaemonAddsOnlyMissingRouteOnMatchingHomeLink() throws {
        XCTAssertEqual(try runDaemon(arp: homeARP, lookup: noExactRoute),
                       "-n add -net 192.168.4.0/23 -interface en7 -proto1 -proto2")
        XCTAssertEqual(try runDaemon(arp: homeARP, lookup: nativeRoute), "")
        XCTAssertEqual(try runDaemon(arp: homeARP, lookup: nativeRoute.replacingOccurrences(of: "en7", with: "utun1")), "")
        XCTAssertEqual(try runDaemon(arp: "", lookup: noExactRoute), "")
        XCTAssertEqual(try runDaemon(arp: homeARP.replacingOccurrences(of: "en7", with: "en8"), lookup: noExactRoute), "")
        XCTAssertEqual(try runDaemon(arp: homeARP.replacingOccurrences(of: "2:3:4", with: "2:3:9"), lookup: noExactRoute), "")
        XCTAssertEqual(try runDaemon(arp: homeARP, lookup: noExactRoute, address: "192.168.6.20"), "")
        XCTAssertEqual(try runDaemon(arp: homeARP, lookup: noExactRoute, mask: "0xffffff00"), "")
    }

    func testUninstallKeepsNormalRoutesAndRemovesOnlyOwnExactMatch() throws {
        let owned = nativeRoute.replacingOccurrences(of: "CLONING", with: "PROTO1,PROTO2")
        XCTAssertEqual(try runDaemon(arp: "", lookup: nativeRoute, mode: "--remove"), "")
        XCTAssertEqual(try runDaemon(arp: "", lookup: owned, mode: "--remove"),
                       "-n delete -net 192.168.4.0/23 -interface en7")
        XCTAssertEqual(try runDaemon(arp: "", lookup: owned.replacingOccurrences(of: "en7", with: "utun1"), mode: "--remove"), "")
        let wrongMask = owned.replacingOccurrences(of: "255.255.254.0", with: "255.255.255.0")
        XCTAssertEqual(try runDaemon(arp: "", lookup: wrongMask, mode: "--remove"), "")
    }

    func testUninstallContinuesIfJobAlreadyUnloadedButStopsIfStillLoaded() {
        for (bootoutStatus, loadedChecks, exitCode) in [(0, 0, 0), (3, 0, 0), (36, 1, 0), (36, 3, 1)] {
            let script = """
            set -eu
            print_calls=0
            launchctl() {
                case "$1" in
                    bootout) return \(bootoutStatus) ;;
                    print)
                        print_calls=$((print_calls + 1))
                        [ "$print_calls" -le \(loadedChecks) ]
                        ;;
                esac
            }
            sleep() { :; }
            \(LocalDirectRouteService.unloadCommand)
            printf 'continue uninstall'
            """
            let result = ShellExecutor.execute(executable: "/bin/bash", arguments: ["-c", script], timeout: 2)
            XCTAssertEqual(result.exitCode, Int32(exitCode))
            XCTAssertEqual(result.output, exitCode == 0 ? "continue uninstall" : "")
        }
    }

    func testUninstallRechecksWhenMarkedRouteVanishesDuringDelete() throws {
        let owned = nativeRoute.replacingOccurrences(of: "CLONING", with: "PROTO1,PROTO2")
        for (afterDelete, exitCode) in [(noExactRoute, 0), (nativeRoute, 0), (owned, 1)] {
            let result = try executeDaemon(arp: "", lookup: owned, mode: "--remove", lookupAfterFailedDelete: afterDelete)
            XCTAssertEqual(result.exitCode, Int32(exitCode), result.output)
            // A replacement or missing normal route belongs to macOS and the VPN.
            XCTAssertEqual(result.output, "-n delete -net 192.168.4.0/23 -interface en7")
        }
    }

    private func runDaemon(
        arp: String, lookup: String, address: String = "192.168.5.44",
        mask: String = "0xfffffe00", mode: String = ""
    ) throws -> String {
        let result = try executeDaemon(arp: arp, lookup: lookup, address: address, mask: mask, mode: mode)
        XCTAssertEqual(result.exitCode, 0, result.output)
        return result.output
    }

    private func executeDaemon(
        arp: String, lookup: String, address: String = "192.168.5.44", mask: String = "0xfffffe00",
        mode: String, lookupAfterFailedDelete: String? = nil
    ) throws -> ShellExecutor.Result {
        let home = try XCTUnwrap(LocalDirectRouteService.HomeNetwork(route: route()))
        // Shell functions shadow every network command. This exercises the
        // generated script, with native awk, without touching the actual routes.
        let fixture = """
        ifconfig() {
            printf '%s\\n' 'en7: flags=8863<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST>' \
              '    inet \(address) netmask \(mask) broadcast 192.168.5.255'
        }
        arp() { printf '%s\\n' '\(arp)'; }
        did_delete=false
        route() {
            if [ "$2" = get ]; then
                if $did_delete; then
                    printf '%s\\n' '\(lookupAfterFailedDelete ?? lookup)'
                else
                    printf '%s\\n' '\(lookup)'
                fi
            else
                printf '%s\\n' "$*"
                did_delete=true
                return \(lookupAfterFailedDelete == nil ? 0 : 1)
            fi
        }
        """
        let script = fixture + "\n" + LocalDirectRouteService.makeDaemonScript(home)
        return ShellExecutor.execute(executable: "/bin/bash", arguments: ["-c", script, "--", mode], timeout: 2)
    }
}
