import Foundation
import AppKit
import Network
import OSLog

enum ConnectionError: LocalizedError {
    case invalidAddress
    case connectionFailed
    case authenticationFailed
    case timeout
    case screenSharingNotPermitted(String) // The "sticky" macOS bug
    case remoteServiceDown
    case resolutionFailed(String)
    case unknown(Error)
    
    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "Invalid IP address or hostname"
        case .connectionFailed:
            return "Failed to establish connection"
        case .authenticationFailed:
            return "Authentication failed"
        case .timeout:
            return "Connection timed out"
        case .screenSharingNotPermitted(let ip):
            return "Screen Sharing not permitted on \(ip). The remote machine needs to restart its Screen Sharing service."
        case .remoteServiceDown:
            return "Remote Screen Sharing service is not running"
        case .resolutionFailed(let reason):
            return "Could not resolve device address: \(reason)"
        case .unknown(let error):
            return error.localizedDescription
        }
    }
    
    var recoverySuggestion: String? {
        switch self {
        case .screenSharingNotPermitted:
            return """
            This is a known macOS bug. To fix:
            
            ON THE REMOTE MACHINE:
            1. System Settings → General → Sharing
            2. Turn OFF Screen Sharing
            3. Wait 5 seconds
            4. Turn ON Screen Sharing
            
            Or if TidalDrift is running there, use "Fix Remote" button.
            """
        case .remoteServiceDown:
            return "Enable Screen Sharing on the remote machine in System Settings → General → Sharing"
        case .resolutionFailed:
            return "The device may have changed IP address or be offline. Try refreshing the device list."
        default:
            return nil
        }
    }
}

enum ScreenShareMode {
    case control
    case observe
}

class ScreenShareConnectionService: @unchecked Sendable {
    static let shared = ScreenShareConnectionService()
    
    private let logger = Logger(subsystem: "com.tidaldrift", category: "ScreenShareConnection")
    
    // Store active connections to prevent premature deallocation
    private var activeConnections: [UUID: NWConnection] = [:]
    private let connectionsLock = NSLock()
    
    private init() {}
    
    func connect(to device: DiscoveredDevice, mode: ScreenShareMode = .control, username: String? = nil) async throws {
        logger.info("🔌 Connecting to '\(device.name)'...")

        // Some callers (including the app-control panel) bypass the dashboard's
        // wake preparation. A fresh Bonjour record can still be a sleep proxy;
        // allow the real service time to wake before the short resolver budget.
        await WakeOnLANService.shared.prepareForConnection(to: device, service: .screenSharing)
        try Task.checkCancellation()
        
        // Use the resolved address to avoid a second, potentially ambiguous mDNS lookup.
        let resolved: ConnectionResolver.ResolvedAddress
        do {
            resolved = try await ConnectionResolver.shared.resolve(
                device: device,
                strategy: .ipFirst,
                timeout: 5.0
            )
            logger.info("🔌 Resolved address: \(resolved.address) via \(resolved.method.rawValue)")
        } catch let error as ConnectionResolver.ResolutionError {
            logger.error("🔌 Resolution failed: \(error.localizedDescription)")
            throw ConnectionError.resolutionFailed(error.localizedDescription)
        }
        
        // Password-only servers (such as TigerVNC) can reject Screen Sharing
        // when a username hint makes it attempt Mac-style authentication.
        var hint = username
        if let username, !username.isEmpty,
           let types = await Self.probeVNCSecurityTypes(address: resolved.address, port: resolved.port),
           !Self.serverAcceptsUsername(securityTypes: types) {
            hint = nil
        }
        guard let url = resolved.vncURL(username: hint) else { throw ConnectionError.invalidAddress }
        try await Self.openScreenSharing(url)
        await NetworkDiscoveryService.shared.recordConnection(to: device, address: resolved.address)
    }

    /// Let Screen Sharing handle authentication and its own Keychain prompts.
    /// Never send a password to Launch Services, a script, or a URL handler.
    @MainActor
    private static func openScreenSharing(_ url: URL) async throws {
        try Task.checkCancellation()
        let workspace = NSWorkspace.shared
        guard let application = workspace.urlForApplication(withBundleIdentifier: "com.apple.ScreenSharing") else {
            throw ConnectionError.connectionFailed
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.addsToRecentItems = false
        do {
            _ = try await workspace.open([url], withApplicationAt: application, configuration: configuration)
        } catch {
            try Task.checkCancellation()
            throw ConnectionError.connectionFailed
        }
    }

    // MARK: - RFB security probe

    /// Security types macOS Screen Sharing authenticates with a username:
    /// Apple's DH/system auth family (30-36, offered by macOS hosts; measured
    /// [30, 33, 35, 36] on a Tahoe host) and the RealVNC RSA-AES family
    /// (5/6/129/130/133/134). Classic VncAuth (2), None (1), Tight (16), and
    /// VeNCrypt (19) take no username; handing Screen Sharing one against
    /// such a server aborts the connect as "incompatible software".
    private static let usernameCapableSecurityTypes: Set<UInt8> = [5, 6, 30, 31, 32, 33, 34, 35, 36, 129, 130, 133, 134]

    /// Whether a server offering `securityTypes` can consume a username.
    static func serverAcceptsUsername(securityTypes: Set<UInt8>) -> Bool {
        !securityTypes.isDisjoint(with: usernameCapableSecurityTypes)
    }

    /// Read the RFB handshake just far enough to learn the server's offered
    /// security types (server version, client version reply, type list),
    /// then close. Returns nil when the answer is unknowable (connect
    /// failure, timeout, pre-3.7 server that sends no list); callers must
    /// treat nil as "unknown" and keep their existing behavior.
    static func probeVNCSecurityTypes(address: String, port: Int, timeout: TimeInterval = 2.5) async -> Set<UInt8>? {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)),
              let parameters = NetworkUtils.probeParameters(for: address) else { return nil }
        let queue = DispatchQueue(label: "com.tidaldrift.rfbprobe")

        return await withCheckedContinuation { (continuation: CheckedContinuation<Set<UInt8>?, Never>) in
            let connection = NWConnection(host: NWEndpoint.Host(address), port: nwPort, using: parameters)
            let didResume = AtomicFlag()

            let finish: @Sendable (Set<UInt8>?) -> Void = { result in
                guard didResume.compareAndSwap(expected: false, desired: true) else { return }
                connection.cancel()
                continuation.resume(returning: result)
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.receive(minimumIncompleteLength: 12, maximumLength: 12) { data, _, _, _ in
                        guard let data, data.count == 12,
                              let version = String(data: data, encoding: .ascii),
                              version.hasPrefix("RFB "),
                              !version.hasPrefix("RFB 003.003") else {
                            // Not RFB, or a 3.3 server that sends a single
                            // u32 type instead of a list: unknown.
                            finish(nil)
                            return
                        }
                        connection.send(content: Data("RFB 003.008\n".utf8), completion: .contentProcessed { error in
                            guard error == nil else {
                                finish(nil)
                                return
                            }
                            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { countData, _, _, _ in
                                guard let count = countData?.first, count > 0 else {
                                    finish(nil)
                                    return
                                }
                                connection.receive(minimumIncompleteLength: Int(count), maximumLength: Int(count)) { typesData, _, _, _ in
                                    guard let typesData, typesData.count == Int(count) else {
                                        finish(nil)
                                        return
                                    }
                                    finish(Set(typesData))
                                }
                            }
                        })
                    }
                case .failed, .cancelled:
                    finish(nil)
                default:
                    break
                }
            }

            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    private func deviceForService(_ device: DiscoveredDevice, port: Int) -> DiscoveredDevice {
        var target = device
        target.port = port
        return target
    }

    func connectToFileShare(device: DiscoveredDevice, username: String? = nil) async throws {
        // Check if already mounted
        if let mountedURL = findMountedShare(for: device) {
            logger.info("📁 File Share: Already mounted at \(mountedURL.path), opening in Finder")
            await MainActor.run {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: mountedURL.path)
            }
            return
        }
        
        // Resolve address using hostname-first strategy
        let resolved: ConnectionResolver.ResolvedAddress
        do {
            resolved = try await ConnectionResolver.shared.resolve(
                device: deviceForService(device, port: 445),
                strategy: .ipFirst,
                timeout: 5.0
            )
        } catch let error as ConnectionResolver.ResolutionError {
            throw ConnectionError.resolutionFailed(error.localizedDescription)
        }
        
        let connectionAddress = resolved.address
        await NetworkDiscoveryService.shared.recordConnection(to: device, address: resolved.address)

        let urlString: String
        if let username = username {
            let escapedUser = username.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? username
            urlString = "smb://\(escapedUser)@\(connectionAddress)"
        } else {
            urlString = "smb://\(connectionAddress)"
        }
        
        logger.info("📁 Connecting to file share: \(connectionAddress)")
        
        guard let url = URL(string: urlString) else {
            throw ConnectionError.invalidAddress
        }
        
        let success = await MainActor.run {
            NSWorkspace.shared.open(url)
        }
        
        if !success {
            throw ConnectionError.connectionFailed
        }
    }
    
    func connectToAFP(device: DiscoveredDevice, username: String? = nil) async throws {
        // Check if already mounted
        if let mountedURL = findMountedShare(for: device) {
            logger.info("📁 AFP: Already mounted at \(mountedURL.path), opening in Finder")
            await MainActor.run {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: mountedURL.path)
            }
            return
        }
        
        // Resolve address using hostname-first strategy
        let resolved: ConnectionResolver.ResolvedAddress
        do {
            resolved = try await ConnectionResolver.shared.resolve(
                device: deviceForService(device, port: 548),
                strategy: .ipFirst,
                timeout: 5.0
            )
        } catch let error as ConnectionResolver.ResolutionError {
            throw ConnectionError.resolutionFailed(error.localizedDescription)
        }
        
        let connectionAddress = resolved.address
        await NetworkDiscoveryService.shared.recordConnection(to: device, address: resolved.address)

        let urlString: String
        if let username = username {
            let escapedUser = username.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? username
            urlString = "afp://\(escapedUser)@\(connectionAddress)"
        } else {
            urlString = "afp://\(connectionAddress)"
        }
        
        logger.info("📁 Connecting to AFP share: \(connectionAddress)")
        
        guard let url = URL(string: urlString) else {
            throw ConnectionError.invalidAddress
        }
        
        let success = await MainActor.run {
            NSWorkspace.shared.open(url)
        }
        
        if !success {
            throw ConnectionError.connectionFailed
        }
    }
    
    /// Finds a mounted network share that belongs to the target device
    private func findMountedShare(for device: DiscoveredDevice) -> URL? {
        let volumesPath = URL(fileURLWithPath: "/Volumes")
        
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: volumesPath,
            includingPropertiesForKeys: [.volumeIsRemovableKey, .volumeURLForRemountingKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        
        // Look for network volumes that might match the device
        for volumeURL in contents {
            // Check if it's a network volume
            if let remountURL = try? volumeURL.resourceValues(forKeys: [.volumeURLForRemountingKey]).volumeURLForRemounting,
               let host = remountURL.host {
                // Match by IP address or hostname
                let hostLower = host.lowercased()
                let deviceHost = device.hostname.lowercased().replacingOccurrences(of: ".local", with: "")
                let deviceName = device.name.lowercased()
                
                if host == device.ipAddress ||
                   hostLower == deviceHost ||
                   hostLower.contains(deviceName) ||
                   deviceName.contains(hostLower) {
                    return volumeURL
                }
            }
        }
        
        return nil
    }
    
    func connectToSSH(device: DiscoveredDevice, username: String? = nil) {
        let user = username ?? NSUserName()
        
        logger.info("🔌 SSH: Preparing connection to '\(device.name)'")
        
        // Use async task to resolve address
        Task {
            let host: String
            do {
                // Try to resolve using hostname-first strategy
                let resolved = try await ConnectionResolver.shared.resolve(
                    device: deviceForService(device, port: 22),
                    strategy: .ipFirst,
                    timeout: 5.0
                )
                host = resolved.address
                await NetworkDiscoveryService.shared.recordConnection(to: device, address: resolved.address)
                logger.info("🔌 SSH: Resolved host: \(host)")
            } catch {
                // Fall back to cached IP
                host = device.ipAddress
                logger.warning("🔌 SSH: Resolution failed, using cached IP: \(host)")
            }
            
            // Guard against invalid host
            guard !host.isEmpty, host != "Unknown", host != "Resolving..." else {
                logger.error("❌ SSH: Invalid host address: \(host)")
                return
            }
            
            guard Self.isSafeSSHComponent(user),
                  Self.isSafeSSHComponent(host) else {
                logger.error("❌ SSH: Rejected unsafe SSH target")
                return
            }

            let target = "\(user)@\(host)"
            let sshCommand = [
                "ssh",
                "-o",
                "StrictHostKeyChecking=accept-new",
                Self.shellSingleQuoted(target)
            ].joined(separator: " ")
            
            let appleScript = """
            tell application "Terminal"
                activate
                set newWindow to do script "\(Self.appleScriptEscaped(sshCommand))"
                set current settings of newWindow to settings set "Basic"
            end tell
            """
            
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", appleScript]
            
            do {
                try process.run()
                logger.info("✅ SSH: Terminal launched for \(user)@\(host)")
            } catch {
                logger.error("❌ SSH: Failed to launch Terminal: \(error)")
                
                // Fallback: try opening terminal URL
                await MainActor.run {
                    var components = URLComponents()
                    components.scheme = "ssh"
                    components.user = user
                    components.host = host
                    if let url = components.url {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
    }

    /// Alphanumerics plus a few host/user punctuation marks, and never a
    /// leading `-`: `user@host` is passed to ssh as a positional argument,
    /// so `-Gfoo@host` would be parsed as an option.
    static func isSafeSSHComponent(_ value: String) -> Bool {
        let pattern = #"^[A-Za-z0-9._%+@][A-Za-z0-9._%+\-@]*$"#
        return value.range(of: pattern, options: .regularExpression) != nil
    }

    private static func shellSingleQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private static func appleScriptEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
    
    /// Test connection to a specific address and port
    func testConnection(to ipAddress: String, port: Int = 5900) async -> Bool {
        return await ConnectionResolver.shared.testConnection(address: ipAddress, port: port, timeout: 5.0)
    }
    
    /// Test connection to a device using smart resolution
    func testConnectionToDevice(_ device: DiscoveredDevice) async -> Bool {
        do {
            _ = try await ConnectionResolver.shared.resolve(
                device: device,
                strategy: .ipFirst,
                timeout: 5.0
            )
            // If we successfully resolved, the device is reachable
            return true
        } catch {
            logger.warning("🔌 Connection test failed for '\(device.name)': \(error.localizedDescription)")
            return false
        }
    }
    
    private func cleanupConnection(id: UUID) {
        connectionsLock.lock()
        if let connection = activeConnections[id] {
            connection.cancel()
        }
        connectionsLock.unlock()
    }
    
    // MARK: - Local Screen Sharing Fix
    
    /// Restart the local Screen Sharing service (fixes "not permitted" error).
    /// Goes through the admin-prompted launchctl path; there is no GUI
    /// scripting or `sudo` fallback, neither of which can work from an app
    /// without a TTY.
    func restartLocalScreenSharing() async -> Bool {
        await SharingConfigurationService.shared.restartScreenSharing()
    }
}
