import Foundation
import OSLog

/// Manages the existing opt-in home LAN route. The daemon only adds a missing
/// route when the recorded interface, subnet, and gateway MAC are present.
/// It leaves routes managed by macOS, the VPN, or another tool untouched.
final class LocalDirectRouteService {
    static let shared = LocalDirectRouteService()
    private let logger = Logger(subsystem: "com.tidaldrift", category: "DirectRoute")

    static let label = "com.tidaldrift.direct-route"
    private static let scriptMarker = "# TidalDrift Direct Route v2"
    /// Root-owned home for the daemon script. /usr/local/bin is admin-user
    /// writable on Homebrew Macs, so a script there that root runs every 15 s
    /// is a promptless root escalation for any process running as that user.
    /// /Library/PrivilegedHelperTools is root:wheel 755 by convention.
    private let binDirectory = "/Library/PrivilegedHelperTools"
    private var binPath: String { "\(binDirectory)/tidaldrift-direct-route.sh" }
    /// Location used by earlier builds; never executed as part of removal.
    private let legacyBinPath = "/usr/local/bin/tidaldrift-direct-route.sh"
    private var plistPath: String { "/Library/LaunchDaemons/\(Self.label).plist" }

    private let subnetKey = "directRouteSubnet"
    private let gatewayKey = "directRouteGateway"

    struct HomeNetwork {
        let interface: String
        let subnet: String
        let mask: String
        let prefix: Int
        let gatewayIP: String
        let gatewayMAC: String
        var subnetCIDR: String { "\(subnet)/\(prefix)" }
        var hexMask: String { String(format: "0x%08x", UInt32.max << (32 - prefix)) }

        init?(route: MetalRoute) {
            guard GatewayDetection.isLANInterface(route.interface),
                  let address = Self.ipv4(route.source), let gateway = Self.ipv4(route.network.gateway),
                  let bits = Self.ipv4(route.network.mask), let mac = GatewayDetection.canonicalMAC(route.network.mac)
            else { return nil }
            let prefix = bits.nonzeroBitCount
            guard (1...30).contains(prefix), UInt32.max << (32 - prefix) == bits else { return nil }
            let network = address & bits
            let broadcast = network | ~bits
            guard gateway != address, network < gateway, gateway < broadcast,
                  network < address, address < broadcast,
                  // Keep the entire route inside one RFC 1918 range.
                  [(0x0a000000, 0x0affffff), (0xac100000, 0xac1fffff), (0xc0a80000, 0xc0a8ffff)]
                    .contains(where: { network >= $0.0 && broadcast <= $0.1 }) else { return nil }
            interface = route.interface
            self.prefix = prefix
            subnet = Self.dotted(network)
            mask = Self.dotted(bits)
            gatewayIP = Self.dotted(gateway)
            gatewayMAC = mac
        }

        private static func ipv4(_ text: String) -> UInt32? {
            var value = in_addr()
            guard inet_pton(AF_INET, text, &value) == 1 else { return nil }
            let number = UInt32(bigEndian: value.s_addr)
            return text == dotted(number) ? number : nil
        }

        private static func dotted(_ value: UInt32) -> String {
            [24, 16, 8, 0].map { String((value >> $0) & 255) }.joined(separator: ".")
        }
    }

    struct Status {
        let installed: Bool
        let needsReenable: Bool
        let subnet: String?
        /// Interface the home gateway currently routes through (en* = direct,
        /// utun* = still in the VPN tunnel), or nil if unknown / away.
        let routingInterface: String?
        var isActive: Bool {
            guard let iface = routingInterface else { return false }
            return !needsReenable && GatewayDetection.isLANInterface(iface)
        }
    }

    var isInstalled: Bool { FileManager.default.fileExists(atPath: plistPath) }

    func currentStatus() -> Status {
        let subnet = UserDefaults.standard.string(forKey: subnetKey)
        var iface: String?
        if let gateway = UserDefaults.standard.string(forKey: gatewayKey),
           NetworkUtils.isLocalNetworkAddress(gateway) {
            let result = ShellExecutor.execute(executable: "/sbin/route", arguments: ["-n", "get", gateway], timeout: 2)
            if result.exitCode == 0 { iface = value(of: "interface", in: result.output) }
        }
        let installed = isInstalled
        let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: binPath))
        defer { try? handle?.close() }
        let header = (try? handle?.read(upToCount: 128)) ?? Data()
        let current = String(bytes: header, encoding: .utf8)?.hasPrefix("#!/bin/bash\n\(Self.scriptMarker)\n") == true
        return Status(installed: installed, needsReenable: installed && !current, subnet: subnet, routingInterface: iface)
    }

    // MARK: - Detection (user level)

    func detectHomeNetwork() async -> HomeNetwork? {
        await Task.detached {
            let matches = NetworkInventory.read([]).home.compactMap(HomeNetwork.init(route:))
            return matches.first(where: { $0.interface == "en0" }) ?? matches.first
        }.value
    }

    // MARK: - Enable / disable (privileged)

    @discardableResult
    func enable(_ home: HomeNetwork) async -> Bool {
        let scriptB64 = Data(Self.makeDaemonScript(home).utf8).base64EncodedString()
        let plistB64 = Data(makePlist().utf8).base64EncodedString()

        // Stage both files as root. An older install must be turned off first.
        // No user-owned executable or preference is used by the root command.
        let command = """
        set -eu
        export PATH=/usr/sbin:/sbin:/usr/bin:/bin
        test ! -e '\(plistPath)'
        install -d -o root -g wheel -m 755 '\(binDirectory)'
        dir="$(mktemp -d '\(binDirectory)/.tidaldrift-route.XXXXXX')"
        trap 'rm -rf "$dir"' EXIT
        printf %s '\(scriptB64)' | base64 -D > "$dir/script"
        printf %s '\(plistB64)' | base64 -D > "$dir/plist"
        chown root:wheel "$dir/script" "$dir/plist"
        chmod 755 "$dir/script"
        chmod 644 "$dir/plist"
        mv -f "$dir/script" '\(binPath)'
        mv -f "$dir/plist" '\(plistPath)'
        if ! launchctl enable 'system/\(Self.label)' || ! launchctl bootstrap system '\(plistPath)'; then
            if ! launchctl print 'system/\(Self.label)' >/dev/null 2>&1; then
                rm -f '\(plistPath)' '\(binPath)'
            fi
            exit 1
        fi
        """

        let ok = await runAdmin(command)
        if ok {
            UserDefaults.standard.set(home.subnetCIDR, forKey: subnetKey)
            UserDefaults.standard.set(home.gatewayIP, forKey: gatewayKey)
            logger.info("Direct routing enabled for \(home.subnetCIDR, privacy: .public) via \(home.interface, privacy: .public)")
        }
        return ok
    }

    @discardableResult
    func disable() async -> Bool {
        let ok = await runAdmin("""
        set -eu
        export PATH=/usr/sbin:/sbin:/usr/bin:/bin
        \(Self.unloadCommand)
        if test -f '\(binPath)' && test ! -L '\(binPath)' &&
            test "$(stat -f '%u:%Sp' '\(binPath)')" = '0:-rwxr-xr-x' &&
            grep -Fxq '\(Self.scriptMarker)' '\(binPath)'; then
            /bin/bash '\(binPath)' --remove
        fi
        rm -f '\(plistPath)' '\(binPath)' '\(legacyBinPath)'
        """)
        if ok {
            UserDefaults.standard.removeObject(forKey: subnetKey)
            UserDefaults.standard.removeObject(forKey: gatewayKey)
            logger.info("Direct routing disabled")
        }
        return ok
    }

    static var unloadCommand: String {
        // A nonzero bootout is harmless if the job is already unloaded. Give
        // a running tick time to exit, but never clean up while still loaded.
        """
        for attempt in 1 2 3; do
            if launchctl bootout 'system/\(label)' 2>/dev/null ||
                ! launchctl print 'system/\(label)' >/dev/null 2>&1; then
                break
            fi
            if [ "$attempt" -eq 3 ]; then exit 1; fi
            sleep 1
        done
        """
    }

    // MARK: - Daemon templates

    static func makeDaemonScript(_ home: HomeNetwork) -> String {
        #"""
        #!/bin/bash
        \#(scriptMarker)
        set -u
        export PATH=/usr/sbin:/sbin:/usr/bin:/bin
        export LC_ALL=C

        IFACE='\#(home.interface)'
        SUBNET='\#(home.subnet)'
        CIDR='\#(home.subnetCIDR)'
        MASK='\#(home.mask)'
        HEXMASK='\#(home.hexMask)'
        PREFIX='\#(home.prefix)'
        GATEWAY='\#(home.gatewayIP)'
        MAC='\#(home.gatewayMAC)'

        \#(daemonFunctions)

        case "${1-}" in
          --remove)
            # Remove only our override. The system might not have a connected
            # subnet route underneath it yet; never install a new override on
            # disable. Reconnecting the LAN lets macOS recreate its own route.
            if exact_route 1; then
              route -n delete -net "$CIDR" -interface "$IFACE" || ! exact_route 1
            fi
            ;;
          "")
            home_subnet_present && gateway_mac_ok || exit 0
            exact_route 0 && exit 0
            route -n add -net "$CIDR" -interface "$IFACE" -proto1 -proto2
            ;;
          *) exit 2 ;;
        esac
        """#
    }

    private static let daemonFunctions = #"""
        home_subnet_present() {
          ifconfig "$IFACE" inet 2>/dev/null |
            awk -v subnet="$SUBNET" -v mask="$HEXMASK" -v prefix="$PREFIX" '
              function ipv4(s,  a) {
                if (split(s, a, /[.]/) != 4) return -1
                return ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4]
              }
              NR == 1 { up = ($0 ~ /[<,]UP[,>]/) }
              $1 == "inet" && $3 == "netmask" && $4 == mask {
                size = 2 ^ (32 - prefix)
                if (int(ipv4($2) / size) * size == ipv4(subnet)) found = 1
              }
              END { exit !(up && found) }
            '
        }

        gateway_mac_ok() {
          arp -n -i "$IFACE" "$GATEWAY" 2>/dev/null |
            awk -v iface="$IFACE" -v gateway="($GATEWAY)" -v expected="$MAC" '
              $2 == gateway && $3 == "at" && $5 == "on" && $6 == iface {
                if (split(tolower($4), bytes, ":") != 6) next
                actual = ""
                for (i = 1; i <= 6; i++) {
                  if (bytes[i] !~ /^[0-9a-f][0-9a-f]?$/) next
                  actual = actual (i == 1 ? "" : ":") (length(bytes[i]) == 1 ? "0" : "") bytes[i]
                }
                if (actual == expected) found = 1
              }
              END { exit !found }
            '
        }

        # Darwin's -net get supplies the destination and mask of the candidate
        # route. The two protocol bits mark only routes this daemon installed.
        exact_route() {
          route -n get -net "$CIDR" 2>/dev/null |
            awk -v subnet="$SUBNET" -v mask="$MASK" -v iface="$IFACE" -v owned="$1" '
              $1 == "destination:" { dest = $2 }
              $1 == "mask:" { bits = $2 }
              $1 == "interface:" { link = $2 }
              $1 == "flags:" {
                ours = ($2 ~ /[<,]PROTO1[,>]/ && $2 ~ /[<,]PROTO2[,>]/ &&
                        $2 ~ /[<,]STATIC[,>]/ && $2 !~ /[<,]GATEWAY[,>]/)
              }
              END { exit !(dest == subnet && bits == mask && (!owned || (link == iface && ours))) }
            '
        }
        """#

    private func makePlist() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(Self.label)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(binPath)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>StartInterval</key>
            <integer>15</integer>
            <key>WatchPaths</key>
            <array>
                <string>/etc/resolv.conf</string>
                <string>/Library/Preferences/SystemConfiguration/NetworkInterfaces.plist</string>
            </array>
            <key>StandardErrorPath</key>
            <string>/var/log/tidaldrift-direct-route.err</string>
            <key>StandardOutPath</key>
            <string>/var/log/tidaldrift-direct-route.out</string>
        </dict>
        </plist>
        """
    }

    // MARK: - Process helpers

    private func runAdmin(_ command: String) async -> Bool {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with administrator privileges"
        return await Task.detached { ShellExecutor.osascript(source).exitCode == 0 }.value
    }

    /// Extract `key: value` from `route get` / `ifconfig`-style output.
    private func value(of key: String, in text: String) -> String? {
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("\(key):") {
                return trimmed.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }
}
