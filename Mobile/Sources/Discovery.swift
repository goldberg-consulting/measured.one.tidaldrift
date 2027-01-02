import Foundation
import Combine
import Network

final class Discovery: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    struct Mac: Identifiable {
        let name: String
        let address: String
        var ready = true
        var screenSharingReady = false
        var screenSharingPort: UInt16 = 5900
        var services: [String] = []
        var allAddresses: [String] = []
        var hostName: String? = nil
        var aliases: [String] = []
        var peerId: String? = nil
        var id: String { address }

        var isConnectable: Bool { ready || screenSharingReady }

        func matches(_ query: String) -> Bool {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return true }
            let queries = Discovery.searchTokens(trimmed)
            var fields = [name, address] + allAddresses + aliases + services
            if let hostName { fields.append(hostName) }
            for field in fields where !field.isEmpty {
                if field.localizedCaseInsensitiveContains(trimmed) { return true }
                let tokens = Discovery.searchTokens(field)
                if tokens.contains(where: { token in queries.contains(where: { token.contains($0) }) }) {
                    return true
                }
            }
            return false
        }
    }

    struct Record {
        let name: String
        let address: String
        let type: String
        let ready: Bool
        var hostName: String? = nil
        var peerId: String? = nil
        var displayName: String? = nil
        var addresses: [String] = []
        var port: UInt16? = nil

        var allIPs: [String] {
            var seen: Set<String> = [address]
            var result = [address]
            for ip in addresses where !ip.isEmpty && seen.insert(ip).inserted {
                result.append(ip)
            }
            return result
        }
    }

    private static let labels = ["_tidaldrift-cast._udp": "Metal", "_tidaldrift._tcp": "TidalDrift",
                                 "_tidaldrop._tcp": "TidalDrop", "_rfb._tcp": "Screen Sharing",
                                 "_smb._tcp": "SMB", "_afpovertcp._tcp": "AFP", "_ssh._tcp": "SSH"]
    private static let txtBrowseTypes: Set<String> = ["_tidaldrift-cast._udp", "_tidaldrift._tcp"]

    static func normalizeSearch(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasSuffix(".") { text.removeLast() }
        if text.hasSuffix(".local") { text = String(text.dropLast(6)) }
        for quote in ["\u{2018}", "\u{2019}", "\u{2032}"] {
            text = text.replacingOccurrences(of: quote, with: "'")
        }
        text = text
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func searchTokens(_ value: String) -> [String] {
        let normalized = normalizeSearch(value)
        guard !normalized.isEmpty else { return [] }
        let stripped = normalized.replacingOccurrences(of: "'", with: "")
        return stripped == normalized || stripped.isEmpty ? [normalized] : [normalized, stripped]
    }

    static func normalizeHostName(_ hostName: String?) -> String? {
        guard let hostName else { return nil }
        var normalized = hostName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasSuffix(".") { normalized.removeLast() }
        if normalized.hasSuffix(".local") { normalized = String(normalized.dropLast(6)) }
        return normalized.isEmpty ? nil : normalized
    }

    private static func normalizePeerId(_ peerId: String?) -> String? {
        guard let peerId else { return nil }
        let trimmed = peerId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    static func parseAddrsTXT(_ value: String?) -> [String] {
        guard let value, !value.isEmpty else { return [] }
        return value.split(separator: ",").compactMap { entry in
            let ip = entry.split(separator: "|", maxSplits: 1).first.map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return MobileLAN.isValidIPv4(ip) ? ip : nil
        }
    }

    static func computers(_ records: [Record]) -> [Mac] {
        var groups: [[Record]] = []
        for record in records {
            let pid = normalizePeerId(record.peerId)
            let host = normalizeHostName(record.hostName)
            let ips = Set(record.allIPs)

            var matchingIndices: [Int] = []
            for (index, group) in groups.enumerated() {
                if let pid, group.contains(where: {
                    guard let other = normalizePeerId($0.peerId) else { return false }
                    return other != pid
                }) {
                    continue
                }
                let matches = group.contains { other in
                    if let pid, let otherPid = normalizePeerId(other.peerId), pid == otherPid { return true }
                    if let host, let otherHost = normalizeHostName(other.hostName), host == otherHost { return true }
                    return !ips.isDisjoint(with: other.allIPs)
                }
                if matches { matchingIndices.append(index) }
            }

            if let first = matchingIndices.first {
                groups[first].append(record)
                for extra in matchingIndices.dropFirst().reversed() {
                    groups[first].append(contentsOf: groups.remove(at: extra))
                }
            } else {
                groups.append([record])
            }
        }

        return groups.compactMap { entries -> Mac? in
            func priority(_ r: Record) -> Int {
                if r.ready { return 0 }
                if r.type == "_tidaldrift-cast._udp" { return 1 }
                if r.type == "_rfb._tcp" { return 2 }
                if r.type == "_tidaldrift._tcp" { return 3 }
                return 4
            }
            let ordered = entries.sorted { (priority($0), $0.name, $0.address) < (priority($1), $1.name, $1.address) }
            guard let best = ordered.first else { return nil }
            let ready = entries.contains(where: \.ready)
            let rfbRecords = entries.filter { $0.type == "_rfb._tcp" }
            let screenSharingReady = !rfbRecords.isEmpty
            let screenSharingPort = rfbRecords.compactMap(\.port).first(where: { $0 > 0 }) ?? 5900
            let targetAddress = best.address

            var allAddresses: [String] = []
            var seenIPs: Set<String> = []
            for ip in [targetAddress] + ordered.flatMap(\.allIPs) where seenIPs.insert(ip).inserted {
                allAddresses.append(ip)
            }

            let explicitDisplay = entries.compactMap { entry -> String? in
                let trimmed = entry.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return trimmed.isEmpty ? nil : trimmed
            }.first
            let humanBonjourName = entries.first {
                !$0.name.isEmpty && $0.name.contains(" ") && !$0.name.contains("-")
            }?.name
            let chosenName = explicitDisplay ?? humanBonjourName ?? best.name

            var aliases: [String] = []
            var seenAliases: Set<String> = []
            for candidate in entries.flatMap({ [$0.name, $0.displayName ?? ""] }) {
                let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && trimmed != chosenName && seenAliases.insert(trimmed).inserted {
                    aliases.append(trimmed)
                }
            }

            let hostName = entries.compactMap { normalizeHostName($0.hostName) }.first
            let labels = Set(entries.compactMap { Self.labels[$0.type] }).sorted()
            let peerIDs = Set(entries
                .filter { $0.type == "_tidaldrift._tcp" }
                .compactMap { normalizePeerId($0.peerId) })
            return Mac(
                name: chosenName,
                address: targetAddress,
                ready: ready,
                screenSharingReady: screenSharingReady,
                screenSharingPort: screenSharingPort,
                services: labels,
                allAddresses: allAddresses,
                hostName: hostName,
                aliases: aliases,
                peerId: peerIDs.count == 1 ? peerIDs.first : nil
            )
        }.sorted {
            if $0.ready != $1.ready { return $0.ready }
            if $0.screenSharingReady != $1.screenSharingReady { return $0.screenSharingReady }
            if $0.name == $1.name { return $0.address < $1.address }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    @Published var hosts: [Mac] = []
    @Published var issue: String?
    @Published var vpnAddress: String?
    @Published var vpnInterface: String?
    private var browsers: [NetServiceBrowser] = []
    private var nwBrowsers: [NWBrowser] = []
    private var pathMonitor: NWPathMonitor?
    private struct Key: Hashable {
        let name: String
        let type: String
        init(name: String, type: String) {
            self.name = name
            self.type = type.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        }
        init(_ service: NetService) {
            self.init(name: service.name, type: service.type)
        }
    }
    private var resolving: [Key: NetService] = [:]
    private var txtCache: [Key: [String: String]] = [:]
    private var records: [Key: Record] = [:]
    private var offSubnetHosts: Set<String> = []
    private var permissionDenied = false

    func search() {
        stop()
        hosts.removeAll()
        issue = nil
        permissionDenied = false
        refreshNetworkState()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.refreshNetworkState() }
        }
        pathMonitor = monitor
        monitor.start(queue: DispatchQueue(label: "TidalDrift.mobile.path"))
        let types = Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") as? [String] ?? []
        for type in types {
            let browser = NetServiceBrowser()
            browsers.append(browser)
            browser.delegate = self
            browser.searchForServices(ofType: type + ".", inDomain: "local.")

            if Self.txtBrowseTypes.contains(type) {
                startNWBrowser(for: type)
            }
        }
    }

    func refreshNetworkState() {
        let vpn = MobileLAN.activeVPNInterfaces().first
        let nextAddress = vpn?.dottedAddress
        let nextInterface = vpn?.name
        if vpnAddress != nextAddress || vpnInterface != nextInterface {
            vpnAddress = nextAddress
            vpnInterface = nextInterface
        }
        publish()
    }

    private func startNWBrowser(for type: String) {
        let params = NWParameters()
        params.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: type, domain: "local."), using: params)
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, self.nwBrowsers.contains(where: { $0 === browser }) else { return }
            if case .failed = state {
                self.permissionDenied = true
                self.publish()
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, changes in
            guard let self, let browser, self.nwBrowsers.contains(where: { $0 === browser }) else { return }
            self.handleNWResults(results, changes: changes)
        }
        nwBrowsers.append(browser)
        browser.start(queue: .main)
    }

    private func handleNWResults(_ results: Set<NWBrowser.Result>, changes: Set<NWBrowser.Result.Change>) {
        var liveKeys: Set<Key> = []
        for result in results {
            guard case .service(let name, let type, _, _) = result.endpoint else { continue }
            let key = Key(name: name, type: type)
            liveKeys.insert(key)
            if case .bonjour(let txtRecord) = result.metadata {
                let dict = txtRecord.dictionary
                if !dict.isEmpty {
                    txtCache[key] = dict
                }
            }
            if let service = resolving[key], service.addresses?.isEmpty == false || service.port > 0 {
                updateRecord(for: service, txtOverride: nil)
            } else if let txt = txtCache[key] {
                synthesizeRecordFromTXT(key: key, txt: txt)
            }
        }
        for change in changes {
            if case .removed(let result) = change,
               case .service(let name, let type, _, _) = result.endpoint {
                let key = Key(name: name, type: type)
                if !liveKeys.contains(key) {
                    txtCache.removeValue(forKey: key)
                    records.removeValue(forKey: key)
                }
            }
        }
        publish()
    }

    private func synthesizeRecordFromTXT(key: Key, txt: [String: String]) {
        let cast = key.type == "_tidaldrift-cast._udp"
        var candidates: [String] = []
        if let ip = txt["ip"], MobileLAN.isValidIPv4(ip) { candidates.append(ip) }
        candidates.append(contentsOf: Self.parseAddrsTXT(txt["addrs"]))
        let localIPs = deduplicatedLocalIPs(from: candidates)
        if let primary = localIPs.first {
            offSubnetHosts.remove(key.name)
            let existing = records[key]
            let ready = cast && txt["auth"] != "0"
            records[key] = Record(
                name: key.name,
                address: primary,
                type: key.type,
                ready: ready,
                hostName: existing?.hostName,
                peerId: txt["peerId"] ?? existing?.peerId,
                displayName: txt["tdname"] ?? existing?.displayName,
                addresses: localIPs
            )
        } else if !candidates.isEmpty {
            offSubnetHosts.insert(key.name)
        }
    }

    func stop() {
        pathMonitor?.cancel()
        pathMonitor = nil
        for browser in browsers { browser.delegate = nil; browser.stop() }
        browsers.removeAll()
        for browser in nwBrowsers { browser.cancel() }
        nwBrowsers.removeAll()
        for service in resolving.values {
            service.stopMonitoring()
            service.delegate = nil
            service.stop()
        }
        resolving.removeAll()
        txtCache.removeAll()
        records.removeAll()
        offSubnetHosts.removeAll()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        permissionDenied = true
        publish()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        let key = Key(service)
        if let old = resolving[key] {
            old.stopMonitoring()
            old.delegate = nil
            old.stop()
        }
        resolving[key] = service
        service.delegate = self
        service.startMonitoring()
        service.resolve(withTimeout: 6)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        let key = Key(service)
        if let existing = resolving.removeValue(forKey: key) {
            existing.stopMonitoring()
            existing.delegate = nil
            existing.stop()
        }
        txtCache.removeValue(forKey: key)
        records.removeValue(forKey: key)
        offSubnetHosts.remove(service.name)
        publish()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        let key = Key(sender)
        guard resolving[key] === sender else { return }
        updateRecord(for: sender, txtOverride: nil)
        publish()
    }

    func netService(_ sender: NetService, didUpdateTXTRecord data: Data) {
        let key = Key(sender)
        guard resolving[key] === sender else { return }
        updateRecord(for: sender, txtOverride: data)
        publish()
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        let key = Key(sender)
        guard resolving[key] === sender else { return }
        if let txt = txtCache[key] {
            synthesizeRecordFromTXT(key: key, txt: txt)
            publish()
        }
    }

    private func updateRecord(for sender: NetService, txtOverride: Data?) {
        let key = Key(sender)
        var txt = txtCache[key] ?? [:]
        if let data = txtOverride ?? sender.txtRecordData() {
            let parsed = NetService.dictionary(fromTXTRecord: data)
            for (k, v) in parsed {
                if let str = String(data: v, encoding: .utf8) {
                    txt[k] = str
                }
            }
            if !txt.isEmpty { txtCache[key] = txt }
        }

        let cast = key.type == "_tidaldrift-cast._udp"
        let peerBeacon = key.type == "_tidaldrift._tcp"
        let portOK = sender.port == 5904 || (sender.port <= 0 && cast && txt["ip"] != nil)
        let ready = cast && portOK && txt["auth"] != "0"

        var addresses: [String] = []
        if (cast || peerBeacon), let ip = txt["ip"], MobileLAN.isValidIPv4(ip) {
            addresses.append(ip)
        }
        if peerBeacon {
            addresses.append(contentsOf: Self.parseAddrsTXT(txt["addrs"]))
        }
        for data in sender.addresses ?? [] where data.count >= MemoryLayout<sockaddr_in>.size {
            var socket = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
            guard socket.sin_family == UInt8(AF_INET) else { continue }
            var bytes = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &socket.sin_addr, &bytes, socklen_t(bytes.count)) != nil {
                addresses.append(String(cString: bytes))
            }
        }

        let localIPs = deduplicatedLocalIPs(from: addresses)
        let resolvedPort: UInt16? = (sender.port > 0 && sender.port <= Int(UInt16.max)) ? UInt16(sender.port) : nil
        if let primary = localIPs.first {
            offSubnetHosts.remove(sender.name)
            records[key] = Record(
                name: sender.name,
                address: primary,
                type: key.type,
                ready: ready,
                hostName: sender.hostName,
                peerId: txt["peerId"],
                displayName: txt["tdname"],
                addresses: localIPs,
                port: resolvedPort
            )
        } else {
            records.removeValue(forKey: key)
            if !addresses.isEmpty {
                offSubnetHosts.insert(sender.name)
            }
        }
    }

    private func deduplicatedLocalIPs(from candidates: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for ip in candidates where MobileLAN.source(for: ip) != nil && seen.insert(ip).inserted {
            result.append(ip)
        }
        return result
    }

    private func publish() {
        hosts = Self.computers(Array(records.values))
        if permissionDenied {
            issue = "Check Local Network access in Settings, then refresh."
        } else if !offSubnetHosts.isEmpty {
            let count = offSubnetHosts.count
            issue = count == 1
                ? "Found a computer on another subnet. Join the same Wi-Fi subnet or connect your VPN to stream over Metal."
                : "Found \(count) computers on another subnet. Join the same Wi-Fi subnet or connect your VPN to stream over Metal."
        } else {
            issue = nil
        }
    }
}
