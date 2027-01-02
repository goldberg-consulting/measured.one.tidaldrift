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

    struct Record: Equatable {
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

    struct RawCandidate: Equatable {
        let name: String
        let type: String
        let ready: Bool
        var hostName: String? = nil
        var peerId: String? = nil
        var displayName: String? = nil
        var candidateAddresses: [String] = []
        var port: UInt16? = nil
        /// Addresses a LocalCast host says it listens on. Empty when unknown.
        var advertisedAddresses: [String] = []
    }

    struct EvaluationResult: Equatable {
        let records: [Record]
        let offSubnetHosts: Set<String>
    }

    struct CandidateStore {
        struct Entry: Equatable {
            let name: String
            let type: String
            var ready: Bool
            var hostName: String?
            var peerId: String?
            var displayName: String?
            var port: UInt16?
            var txtAddresses: [String] = []
            var resolvedAddresses: [String] = []

            var rawCandidate: RawCandidate {
                var merged: [String] = []
                var seen: Set<String> = []
                for ip in txtAddresses + resolvedAddresses where seen.insert(ip).inserted {
                    merged.append(ip)
                }
                return RawCandidate(
                    name: name,
                    type: type,
                    ready: ready,
                    hostName: hostName,
                    peerId: peerId,
                    displayName: displayName,
                    candidateAddresses: merged,
                    port: port,
                    advertisedAddresses: type == "_tidaldrift-cast._udp" ? txtAddresses : []
                )
            }
        }

        private(set) var entries: [Key: Entry] = [:]

        mutating func applyTXT(key: Key, txt: [String: String]) {
            let cast = key.type == "_tidaldrift-cast._udp"
            let peerBeacon = key.type == "_tidaldrift._tcp"
            var freshTXT: [String] = []
            if (cast || peerBeacon), let ip = txt["ip"], MobileLAN.isValidIPv4(ip) {
                freshTXT.append(ip)
            }
            if cast || peerBeacon {
                freshTXT.append(contentsOf: Discovery.parseAddrsTXT(txt["addrs"]))
            }

            var entry = entries[key] ?? Entry(
                name: key.name,
                type: key.type,
                ready: false,
                hostName: nil,
                peerId: nil,
                displayName: nil,
                port: nil
            )
            entry.txtAddresses = freshTXT
            entry.peerId = txt["peerId"]
            entry.displayName = txt["tdname"]
            let portOK = entry.port == 5904 || (entry.port == nil && cast && txt["ip"] != nil)
            entry.ready = cast && portOK && txt["auth"] != "0"

            if entry.txtAddresses.isEmpty && entry.resolvedAddresses.isEmpty {
                entries.removeValue(forKey: key)
            } else {
                entries[key] = entry
            }
        }

        mutating func applyResolution(
            key: Key,
            hostName: String?,
            port: UInt16?,
            resolvedAddresses: [String],
            txt: [String: String]?
        ) {
            let cast = key.type == "_tidaldrift-cast._udp"
            let peerBeacon = key.type == "_tidaldrift._tcp"
            let existing = entries[key]

            let freshTXT: [String]
            let peerId: String?
            let displayName: String?
            let authValue: String?
            let hasTXTIP: Bool
            if let txt {
                var parsed: [String] = []
                if (cast || peerBeacon), let ip = txt["ip"], MobileLAN.isValidIPv4(ip) {
                    parsed.append(ip)
                }
                if cast || peerBeacon {
                    parsed.append(contentsOf: Discovery.parseAddrsTXT(txt["addrs"]))
                }
                freshTXT = parsed
                peerId = txt["peerId"]
                displayName = txt["tdname"]
                authValue = txt["auth"]
                hasTXTIP = txt["ip"] != nil
            } else {
                freshTXT = existing?.txtAddresses ?? []
                peerId = existing?.peerId
                displayName = existing?.displayName
                authValue = nil
                hasTXTIP = !freshTXT.isEmpty
            }

            let validResolved = resolvedAddresses.filter { MobileLAN.isValidIPv4($0) }
            let portOK = port == 5904 || (port == nil && cast && hasTXTIP)
            let ready = cast && portOK && authValue != "0"

            if freshTXT.isEmpty && validResolved.isEmpty {
                entries.removeValue(forKey: key)
            } else {
                entries[key] = Entry(
                    name: key.name,
                    type: key.type,
                    ready: ready,
                    hostName: hostName,
                    peerId: peerId,
                    displayName: displayName,
                    port: port,
                    txtAddresses: freshTXT,
                    resolvedAddresses: validResolved
                )
            }
        }

        mutating func clearTXT(for key: Key) {
            guard var entry = entries[key] else { return }
            entry.txtAddresses = []
            if entry.resolvedAddresses.isEmpty {
                entries.removeValue(forKey: key)
            } else {
                entries[key] = entry
            }
        }

        mutating func remove(key: Key) {
            entries.removeValue(forKey: key)
        }

        mutating func removeAll() {
            entries.removeAll()
        }

        var allCandidates: [RawCandidate] {
            entries.values.map(\.rawCandidate)
        }
    }

    struct Key: Hashable {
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

    struct RetryState {
        static let backoffDelays: [TimeInterval] = [1.0, 2.0, 4.0]
        private var attempts: [Key: Int] = [:]

        mutating func nextDelay(for key: Key) -> TimeInterval? {
            let count = attempts[key, default: 0]
            guard count < Self.backoffDelays.count else { return nil }
            attempts[key] = count + 1
            return Self.backoffDelays[count]
        }

        func attemptCount(for key: Key) -> Int {
            attempts[key, default: 0]
        }

        mutating func reset(for key: Key) {
            attempts.removeValue(forKey: key)
        }

        mutating func resetAll() {
            attempts.removeAll()
        }
    }

    enum VPNBannerState: Equatable {
        case hidden
        case suggestLocalNetworkSetting(vpnAddress: String, suggestedCIDR: String?)
    }

    struct ShareTarget: Identifiable, Equatable {
        let id: String
        let name: String
        let address: String
    }

    private static let labels = ["_tidaldrift-cast._udp": "LocalCast", "_tidaldrift._tcp": "TidalDrift",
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

    static func rankAddresses(_ candidates: [String], routeRank: (String) -> Int?) -> [String] {
        var ranked: [(ip: String, rank: Int, index: Int)] = []
        var seen: Set<String> = []
        for (index, ip) in candidates.enumerated() where MobileLAN.isValidIPv4(ip) && seen.insert(ip).inserted {
            if let rank = routeRank(ip) {
                ranked.append((ip: ip, rank: rank, index: index))
            }
        }
        ranked.sort { ($0.rank, $0.index) < ($1.rank, $1.index) }
        return ranked.map(\.ip)
    }

    static func evaluate(
        candidates: [RawCandidate],
        interfaces: [MobileLAN.Interface],
        routedSource: (UInt32) -> UInt32? = { _ in nil },
        preferLAN: (String) -> Bool = { _ in false }
    ) -> EvaluationResult {
        var routeCache: [UInt32: UInt32?] = [:]
        func cachedSource(for ip: String) -> UInt32? {
            guard let target = MobileLAN.parseIPv4(ip) else { return nil }
            if let cached = routeCache[target] { return cached }
            let resolved = routedSource(target)
            routeCache[target] = resolved
            return resolved
        }

        var records: [Record] = []
        var resolvedNames: Set<String> = []
        var candidateOffSubnetNames: Set<String> = []

        for candidate in candidates {
            var ranked = rankAddresses(candidate.candidateAddresses) { ip in
                MobileLAN.routeRank(
                    for: ip,
                    interfaces: interfaces,
                    routedSource: cachedSource(for: ip),
                    preferLAN: preferLAN(ip)
                )
            }
            // A LocalCast host listens only where it advertises, which for a tunnel-hosted
            // Mac is not the LAN address Bonjour resolves.
            var ready = candidate.ready
            if ready, !candidate.advertisedAddresses.isEmpty {
                if let index = ranked.firstIndex(where: candidate.advertisedAddresses.contains) {
                    ranked.insert(ranked.remove(at: index), at: 0)
                } else {
                    ready = false
                }
            }
            if let primary = ranked.first {
                resolvedNames.insert(candidate.name)
                records.append(Record(
                    name: candidate.name,
                    address: primary,
                    type: candidate.type,
                    ready: ready,
                    hostName: candidate.hostName,
                    peerId: candidate.peerId,
                    displayName: candidate.displayName,
                    addresses: ranked,
                    port: candidate.port
                ))
            } else if !candidate.candidateAddresses.isEmpty {
                candidateOffSubnetNames.insert(candidate.name)
            }
        }

        return EvaluationResult(
            records: records,
            offSubnetHosts: candidateOffSubnetNames.subtracting(resolvedNames)
        )
    }

    static func vpnBannerState(vpnAddress: String?, hasLAN: Bool, hasLocalMacs: Bool) -> VPNBannerState {
        guard let vpnAddress, !vpnAddress.isEmpty else { return .hidden }
        if hasLAN && hasLocalMacs { return .hidden }
        guard !hasLocalMacs else { return .hidden }
        return .suggestLocalNetworkSetting(vpnAddress: vpnAddress, suggestedCIDR: nil)
    }

    static func shouldShowSetupCard(discoveredHostCount: Int, hasIssue: Bool, query: String) -> Bool {
        discoveredHostCount == 0 && !hasIssue && query.isEmpty
    }

    /// Where a retry from a failed session goes. It always carries that session's route choice.
    struct SessionRetry {
        let target: Mac
        /// True when the retry uses Screen Sharing, false for LocalCast.
        let usesScreenSharing: Bool
        let port: UInt16
        let replacingPassword: Bool
        let routeChoice: MobileLAN.RouteChoice
    }

    private static func host(at address: String, in hosts: [Mac]) -> Mac? {
        hosts.first { $0.address == address || $0.allAddresses.contains(address) }
    }

    static func screenSharingFallback(
        address: String,
        hostName: String,
        routeChoice: MobileLAN.RouteChoice,
        hosts: [Mac],
        savedPort: UInt16?
    ) -> SessionRetry {
        let matched = host(at: address, in: hosts)
        let port = matched?.screenSharingPort ?? savedPort ?? 5900
        let target: Mac
        if let matched, routeChoice.retryAddress(suggested: matched.address) == matched.address {
            target = matched
        } else {
            target = Mac(
                name: matched?.name ?? hostName,
                address: routeChoice.retryAddress(suggested: address),
                ready: matched?.ready ?? false,
                screenSharingReady: matched?.screenSharingReady ?? true,
                screenSharingPort: port,
                services: matched?.services ?? [],
                allAddresses: matched?.allAddresses ?? [],
                hostName: matched?.hostName,
                aliases: matched?.aliases ?? [],
                peerId: matched?.peerId
            )
        }
        return SessionRetry(target: target, usesScreenSharing: true, port: port,
                            replacingPassword: false, routeChoice: routeChoice)
    }

    static func changePassword(
        address: String,
        hostName: String,
        usesScreenSharing: Bool,
        port: UInt16,
        routeChoice: MobileLAN.RouteChoice,
        hosts: [Mac]
    ) -> SessionRetry {
        let match = host(at: address, in: hosts)
        let target = Mac(
            name: hostName,
            address: routeChoice.retryAddress(suggested: address),
            ready: !usesScreenSharing,
            screenSharingReady: usesScreenSharing || match?.screenSharingReady == true,
            screenSharingPort: usesScreenSharing ? port : (match?.screenSharingPort ?? 5900)
        )
        return SessionRetry(target: target, usesScreenSharing: usesScreenSharing, port: target.screenSharingPort,
                            replacingPassword: true, routeChoice: routeChoice)
    }

    static func lanShareTargets(
        from hosts: [Mac],
        routeLookup: (String) -> MobileLAN.Route? = { MobileLAN.sharingRoute(for: $0) }
    ) -> [ShareTarget] {
        var targets: [ShareTarget] = []
        var seenAddresses: Set<String> = []
        for mac in hosts {
            let candidates = [mac.address] + mac.allAddresses
            if let lanIP = candidates.first(where: { routeLookup($0)?.kind == .lan }),
               seenAddresses.insert(lanIP).inserted {
                targets.append(ShareTarget(id: lanIP, name: mac.name, address: lanIP))
            }
        }
        return targets
    }

    static func computers(_ records: [Record], routeRank: ((String) -> Int)? = nil) -> [Mac] {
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
            let ordered: [Record]
            if let routeRank {
                ordered = entries.sorted {
                    (routeRank($0.address), priority($0), $0.name, $0.address)
                        < (routeRank($1.address), priority($1), $1.name, $1.address)
                }
            } else {
                ordered = entries.sorted { (priority($0), $0.name, $0.address) < (priority($1), $1.name, $1.address) }
            }
            guard let best = ordered.first else { return nil }
            let ready = entries.contains(where: \.ready)
            let rfbRecords = entries.filter { $0.type == "_rfb._tcp" }
            let screenSharingReady = !rfbRecords.isEmpty
            let screenSharingPort = rfbRecords.compactMap(\.port).first(where: { $0 > 0 }) ?? 5900

            var allAddresses: [String] = []
            var seenIPs: Set<String> = []
            for ip in [best.address] + ordered.flatMap(\.allIPs) where seenIPs.insert(ip).inserted {
                allAddresses.append(ip)
            }
            if let routeRank {
                allAddresses = allAddresses.enumerated()
                    .sorted { (routeRank($0.element), $0.offset) < (routeRank($1.element), $1.offset) }
                    .map(\.element)
                // Keep a ready LocalCast host on the address it listens on.
                if let listener = ordered.first(where: \.ready)?.address,
                   let index = allAddresses.firstIndex(of: listener) {
                    allAddresses.insert(allAddresses.remove(at: index), at: 0)
                }
            }
            let targetAddress = allAddresses.first ?? best.address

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
    @Published var hasLAN = false
    private var browsers: [NetServiceBrowser] = []
    private var nwBrowsers: [NWBrowser] = []
    private var pathMonitor: NWPathMonitor?
    private var resolving: [Key: NetService] = [:]
    private var txtCache: [Key: [String: String]] = [:]
    private var candidateStore = CandidateStore()
    private var retryState = RetryState()
    private var retryWorkItems: [Key: DispatchWorkItem] = [:]
    private var lastLANInterfaces: [MobileLAN.Interface] = []
    private var lastVPNInterfaces: [MobileLAN.Interface] = []
    private var offSubnetHosts: Set<String> = []
    private var permissionDenied = false

    func search() {
        stop()
        hosts.removeAll()
        issue = nil
        permissionDenied = false
        refreshNetworkState(forceReEvaluate: true)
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

    func refreshNetworkState(forceReEvaluate: Bool = false) {
        let interfaces = MobileLAN.currentInterfaces()
        let lanSnapshot = MobileLAN.activeLANInterfaces(in: interfaces).sorted {
            ($0.name, $0.address, $0.mask) < ($1.name, $1.address, $1.mask)
        }
        let vpnSnapshot = MobileLAN.activeVPNInterfaces(in: interfaces).sorted {
            ($0.name, $0.address, $0.mask) < ($1.name, $1.address, $1.mask)
        }

        let nextHasLAN = !lanSnapshot.isEmpty
        if hasLAN != nextHasLAN { hasLAN = nextHasLAN }

        let vpn = vpnSnapshot.first
        let nextAddress = vpn?.dottedAddress
        let nextInterface = vpn?.name
        if vpnAddress != nextAddress || vpnInterface != nextInterface {
            vpnAddress = nextAddress
            vpnInterface = nextInterface
        }

        let lanChanged = lanSnapshot != lastLANInterfaces
        let vpnChanged = vpnSnapshot != lastVPNInterfaces
        lastLANInterfaces = lanSnapshot
        lastVPNInterfaces = vpnSnapshot

        if lanChanged {
            cancelAllRetries()
            retryState.resetAll()
            retryUnresolvedServices()
            publish(interfaces: interfaces)
        } else if vpnChanged || forceReEvaluate {
            publish(interfaces: interfaces)
        }
    }

    func reEvaluateRoutes() {
        publish(interfaces: MobileLAN.currentInterfaces())
    }

    private func retryUnresolvedServices() {
        for (key, service) in resolving where service.addresses?.isEmpty != false {
            retryWorkItems.removeValue(forKey: key)?.cancel()
            service.stop()
            service.resolve(withTimeout: 6)
        }
    }

    private func cancelAllRetries() {
        for work in retryWorkItems.values { work.cancel() }
        retryWorkItems.removeAll()
    }

    private func startNWBrowser(for type: String) {
        let params = NWParameters()
        params.includePeerToPeer = false
        params.prohibitedInterfaceTypes = [.cellular, .other]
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
                if dict.isEmpty {
                    txtCache.removeValue(forKey: key)
                } else {
                    txtCache[key] = dict
                }
            }
            if let service = resolving[key], service.addresses?.isEmpty == false || service.port > 0 {
                updateRecord(for: service, txtOverride: nil)
            } else {
                synthesizeRecordFromTXT(key: key, txt: txtCache[key] ?? [:])
            }
        }
        for change in changes {
            if case .removed(let result) = change,
               case .service(let name, let type, _, _) = result.endpoint {
                let key = Key(name: name, type: type)
                if !liveKeys.contains(key) {
                    txtCache.removeValue(forKey: key)
                    if resolving[key] != nil {
                        candidateStore.clearTXT(for: key)
                    } else {
                        candidateStore.remove(key: key)
                    }
                    retryWorkItems.removeValue(forKey: key)?.cancel()
                    retryState.reset(for: key)
                }
            }
        }
        publish()
    }

    private func synthesizeRecordFromTXT(key: Key, txt: [String: String]) {
        candidateStore.applyTXT(key: key, txt: txt)
    }

    func stop() {
        pathMonitor?.cancel()
        pathMonitor = nil
        cancelAllRetries()
        retryState.resetAll()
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
        candidateStore.removeAll()
        lastLANInterfaces.removeAll()
        lastVPNInterfaces.removeAll()
        offSubnetHosts.removeAll()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        permissionDenied = true
        publish()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        let key = Key(service)
        retryWorkItems.removeValue(forKey: key)?.cancel()
        retryState.reset(for: key)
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
        retryWorkItems.removeValue(forKey: key)?.cancel()
        retryState.reset(for: key)
        if let existing = resolving.removeValue(forKey: key) {
            existing.stopMonitoring()
            existing.delegate = nil
            existing.stop()
        }
        txtCache.removeValue(forKey: key)
        candidateStore.remove(key: key)
        publish()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        let key = Key(sender)
        guard resolving[key] === sender else { return }
        retryWorkItems.removeValue(forKey: key)?.cancel()
        retryState.reset(for: key)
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
        if let delay = retryState.nextDelay(for: key) {
            retryWorkItems.removeValue(forKey: key)?.cancel()
            let work = DispatchWorkItem { [weak self, weak sender] in
                guard let self, let sender, self.resolving[key] === sender else { return }
                self.retryWorkItems.removeValue(forKey: key)
                sender.stop()
                sender.resolve(withTimeout: 6)
            }
            retryWorkItems[key] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func updateRecord(for sender: NetService, txtOverride: Data?) {
        let key = Key(sender)
        let txt: [String: String]?
        if let data = txtOverride ?? sender.txtRecordData() {
            let parsed = NetService.dictionary(fromTXTRecord: data)
            var fresh: [String: String] = [:]
            for (k, v) in parsed {
                if let str = String(data: v, encoding: .utf8) {
                    fresh[k] = str
                }
            }
            if fresh.isEmpty {
                txtCache.removeValue(forKey: key)
            } else {
                txtCache[key] = fresh
            }
            txt = fresh
        } else {
            txt = txtCache[key]
        }

        var resolvedAddresses: [String] = []
        for data in sender.addresses ?? [] where data.count >= MemoryLayout<sockaddr_in>.size {
            var socket = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
            guard socket.sin_family == UInt8(AF_INET) else { continue }
            var bytes = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &socket.sin_addr, &bytes, socklen_t(bytes.count)) != nil {
                resolvedAddresses.append(String(cString: bytes))
            }
        }

        let resolvedPort: UInt16? = (sender.port > 0 && sender.port <= Int(UInt16.max)) ? UInt16(sender.port) : nil
        candidateStore.applyResolution(
            key: key,
            hostName: sender.hostName,
            port: resolvedPort,
            resolvedAddresses: resolvedAddresses,
            txt: txt
        )
    }

    private func publish(interfaces: [MobileLAN.Interface]? = nil) {
        let activeInterfaces = interfaces ?? MobileLAN.currentInterfaces()
        var kernelRouteCache: [UInt32: UInt32?] = [:]
        func kernelSource(for target: UInt32) -> UInt32? {
            if let cached = kernelRouteCache[target] { return cached }
            let resolved = MobileLAN.kernelRouteSource(for: target)
            kernelRouteCache[target] = resolved
            return resolved
        }

        let evaluation = Self.evaluate(
            candidates: candidateStore.allCandidates,
            interfaces: activeInterfaces,
            routedSource: kernelSource,
            preferLAN: { _ in false }
        )
        offSubnetHosts = evaluation.offSubnetHosts
        hosts = Self.computers(evaluation.records) { ip in
            let source = MobileLAN.parseIPv4(ip).flatMap(kernelSource)
            return MobileLAN.routeRank(
                for: ip,
                interfaces: activeInterfaces,
                routedSource: source,
                preferLAN: false
            ) ?? Int.max
        }
        if permissionDenied {
            issue = "Check Local Network access in Settings, then refresh."
        } else if !offSubnetHosts.isEmpty {
            let count = offSubnetHosts.count
            issue = count == 1
                ? "Found a computer on another subnet. Join the same Wi-Fi subnet or connect your VPN to stream over LocalCast."
                : "Found \(count) computers on another subnet. Join the same Wi-Fi subnet or connect your VPN to stream over LocalCast."
        } else {
            issue = nil
        }
    }
}
