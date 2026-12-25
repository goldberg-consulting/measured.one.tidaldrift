import Foundation
import Network
import SwiftUI
import UserNotifications

/// Protocol-agnostic transfer status
enum TidalDropStatus: Equatable {
    case pending
    case transferring
    case completed
    case failed(String)
    
    var isTransferring: Bool {
        if case .transferring = self { return true }
        return false
    }
}

/// Shared listener for encrypted batches and opt-in legacy inbound files.
/// All outgoing Dock drops go through the Tidal Transfer queue.
class TidalDropService: ObservableObject {
    static let shared = TidalDropService()
    static let legacyPreference = "allowLegacyTidalDropReceive"

    static func acceptsLegacyFiles(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: legacyPreference)
    }
    
    @Published var activeTransfers: [UUID: DropTransfer] = [:]
    @Published var isListening = false
    
    struct DropTransfer: Identifiable {
        let id: UUID
        let fileName: String
        let fileSize: Int64
        var progress: Double
        let isIncoming: Bool
        var status: TidalDropStatus
        let remoteEndpoint: String
    }
    
    struct FileMetadata: Codable {
        let fileName: String
        let fileSize: Int64
    }
    
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.tidaldrift.drop", qos: .userInitiated)
    
    // Store active connections to prevent premature deallocation
    private var incomingConnections: [UUID: NWConnection] = [:]
    private let connectionsLock = NSLock()
    
    private init() {
        ensureDestinationFolderExists()
        startListening()
        requestNotificationPermission()
    }
    
    private func ensureDestinationFolderExists() {
        let folder = AppState.shared.settings.tidalDropFolder
        if !FileManager.default.fileExists(atPath: folder.path) {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                print("✅ TidalDrop: Created default destination folder at \(folder.path)")
            } catch {
                print("❌ TidalDrop: Failed to create initial destination folder: \(error.localizedDescription)")
            }
        }
    }
    
    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if granted {
                print("✅ TidalDrop: Notification permission granted")
            } else if let error = error {
                print("❌ TidalDrop: Notification permission error: \(error.localizedDescription)")
            } else {
                print("⚠️ TidalDrop: Notification permission denied")
            }
        }
    }
    
    func startListening() {
        do {
            let params = TidalTransferChannel.tcpParameters()
            listener = try NWListener(using: params, on: 5902)
            
            // Advertise the service via Bonjour so other TidalDrift instances can find it
            let name = NetworkUtils.sanitizedComputerName
            listener?.service = NWListener.Service(name: name, type: "_tidaldrop._tcp")
            
            listener?.stateUpdateHandler = { [weak self] state in
                print("🌊 TidalDrop: Listener state: \(state)")
                switch state {
                case .ready:
                    DispatchQueue.main.async {
                        self?.isListening = true
                    }
                    print("✅ TidalDrop: Listener READY on port 5902")
                case .failed(let error):
                    print("❌ TidalDrop: Listener FAILED: \(error)")
                    DispatchQueue.main.async {
                        self?.isListening = false
                    }
                case .cancelled:
                    print("🌊 TidalDrop: Listener cancelled")
                    DispatchQueue.main.async {
                        self?.isListening = false
                    }
                default:
                    break
                }
            }
            
            listener?.newConnectionHandler = { [weak self] connection in
                print("🌊 TidalDrop: *** INCOMING CONNECTION from \(connection.endpoint) ***")
                self?.handleIncomingConnection(connection)
            }
            
            listener?.start(queue: queue)
            print("🌊 TidalDrop: Starting listener on port 5902...")
        } catch {
            print("❌ TidalDrop: Listener creation failed: \(error)")
        }
    }
    
    func stopListening() {
        listener?.cancel()
        listener = nil
        
        connectionsLock.lock()
        incomingConnections.values.forEach { $0.cancel() }
        incomingConnections.removeAll()
        connectionsLock.unlock()
        
        DispatchQueue.main.async { [weak self] in
            self?.isListening = false
        }
    }
    
    private func handleIncomingConnection(_ connection: NWConnection) {
        let connID = UUID()
        connectionsLock.lock()
        incomingConnections[connID] = connection
        connectionsLock.unlock()
        
        print("🌊 TidalDrop: Handling incoming connection from \(connection.endpoint)")
        
        // Extract remote IP for matching in UI
        let remoteIP: String
        if case .hostPort(let host, _) = connection.endpoint {
            let hostStr = "\(host)"
            if let percentIndex = hostStr.firstIndex(of: "%") {
                remoteIP = String(hostStr[..<percentIndex])
            } else {
                remoteIP = hostStr
            }
        } else {
            remoteIP = "\(connection.endpoint)"
        }
        
        connection.stateUpdateHandler = { [weak self] state in
            print("🌊 TidalDrop: Incoming connection state: \(state)")
            if case .cancelled = state {
                self?.connectionsLock.lock()
                self?.incomingConnections.removeValue(forKey: connID)
                self?.connectionsLock.unlock()
            } else if case .failed = state {
                self?.connectionsLock.lock()
                self?.incomingConnections.removeValue(forKey: connID)
                self?.connectionsLock.unlock()
            }
        }
        
        connection.start(queue: queue)
        
        // 1. Receive metadata size (4 bytes)
        print("🌊 TidalDrop: Waiting for metadata size (4 bytes)...")
        // Every early exit cancels the connection; otherwise a peer that sends
        // a short or malformed header pins the socket open indefinitely.
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, error in
            if let error = error {
                print("❌ TidalDrop: Error receiving metadata size: \(error)")
                connection.cancel()
                return
            }
            guard let self = self, let d = data, d.count == 4 else {
                print("❌ TidalDrop: No data received for metadata size")
                connection.cancel()
                return
            }
            
            if d == TidalTransferChannel.magic {
                Task { @MainActor in TidalTransferInbox.shared.accept(TidalTransferChannel(connection), peer: remoteIP) }
                return
            }

            guard Self.acceptsLegacyFiles() else {
                connection.cancel()
                return
            }
            let metadataSize = Int(d.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
            
            guard metadataSize > 0 && metadataSize <= 1_048_576 else {
                print("❌ TidalDrop: Metadata size out of bounds: \(metadataSize)")
                connection.cancel()
                return
            }
            print("🌊 TidalDrop: Metadata size: \(metadataSize) bytes")
            
            // 2. Receive metadata JSON
            connection.receive(minimumIncompleteLength: metadataSize, maximumLength: metadataSize) { [weak self] data, _, _, error in
                if let error = error {
                    print("❌ TidalDrop: Error receiving metadata: \(error)")
                    connection.cancel()
                    return
                }
                guard let self = self, let d = data else {
                    print("❌ TidalDrop: No data received for metadata")
                    connection.cancel()
                    return
                }
                
                guard Self.acceptsLegacyFiles(), let metadata = try? JSONDecoder().decode(FileMetadata.self, from: d) else {
                    print("❌ TidalDrop: Failed to decode metadata JSON")
                    connection.cancel()
                    return
                }
                
                print("🌊 TidalDrop: Received metadata - File: \(metadata.fileName), Size: \(metadata.fileSize) bytes")
                self.setupIncomingTransfer(connection, metadata: metadata, remoteIP: remoteIP)
            }
        }
    }
    
    /// Sanitize a filename received from the network. Anything that is not a
    /// single plain path component is rejected outright rather than repaired:
    /// `URL.lastPathComponent` returns "/" for the input "/", which used to
    /// pass every check and resolve to the drop folder itself.
    static func sanitizeFilename(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 255,
              name != ".", name != "..", !name.hasPrefix("."),
              !name.contains("/"), !name.contains(":"), !name.contains("\0") else { return nil }
        return name
    }

    /// Largest transfer the receiver will accept. The size comes from an
    /// unauthenticated peer, so without a ceiling one connection could fill
    /// the disk.
    private static let maxIncomingFileSize: Int64 = 64 << 30

    /// The drop listener has no authentication, so only peers on the local
    /// network (private IPv4, IPv6 link-local/ULA, loopback for tests) may
    /// push files.
    static func isAcceptableSender(_ ip: String) -> Bool {
        NetworkUtils.isLocalPeerAddress(ip)
    }

    /// A destination that does not clobber anything already in the folder.
    /// The sender is unauthenticated, so an incoming name must never delete
    /// an existing file; collisions get " (n)" appended before the extension.
    static func uniqueDestination(in folder: URL, for name: String) -> URL {
        let first = folder.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: first.path) else { return first }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for n in 1... {
            let candidate = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            let url = folder.appendingPathComponent(candidate)
            if !FileManager.default.fileExists(atPath: url.path) { return url }
        }
        fatalError("unreachable")
    }
    
    private func setupIncomingTransfer(_ connection: NWConnection, metadata: FileMetadata, remoteIP: String) {
        let transferId = UUID()
        let destinationFolder = AppState.shared.settings.tidalDropFolder
        let didStartDestinationAccess = destinationFolder.startAccessingSecurityScopedResource()
        
        guard let safeName = Self.sanitizeFilename(metadata.fileName),
              metadata.fileSize > 0, metadata.fileSize <= Self.maxIncomingFileSize,
              Self.isAcceptableSender(remoteIP) else {
            print("❌ TidalDrop: Rejected transfer (name/size/sender check failed) from \(remoteIP)")
            if didStartDestinationAccess {
                destinationFolder.stopAccessingSecurityScopedResource()
            }
            connection.cancel()
            return
        }
        
        print("🌊 TidalDrop: Setting up incoming transfer from \(remoteIP)")
        print("   Destination folder: \(destinationFolder.path)")
        
        // Create destination folder
        do {
            try FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
            print("✅ TidalDrop: Destination folder ready")
        } catch {
            print("❌ TidalDrop: Failed to create destination folder: \(error)")
        }
        
        let fileURL = Self.uniqueDestination(in: destinationFolder, for: safeName)
        guard fileURL.deletingLastPathComponent().standardizedFileURL.path == destinationFolder.standardizedFileURL.path else {
            print("❌ TidalDrop: Destination escaped the drop folder; rejecting")
            if didStartDestinationAccess {
                destinationFolder.stopAccessingSecurityScopedResource()
            }
            connection.cancel()
            return
        }
        print("   File will be saved to: \(fileURL.path)")
        
        let transfer = DropTransfer(
            id: transferId,
            fileName: metadata.fileName,
            fileSize: metadata.fileSize,
            progress: 0,
            isIncoming: true,
            status: .transferring,
            remoteEndpoint: remoteIP
        )
        
        DispatchQueue.main.async {
            self.activeTransfers[transferId] = transfer
            self.notifyTransferStarted(fileName: metadata.fileName, isIncoming: true)
            
            // Audible alert for recipient
            NSSound.beep()
        }
        
        // Create empty file
        let created = FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        print("🌊 TidalDrop: Created empty file: \(created)")

        // One handle for the whole transfer. Reopening the file for every
        // 64 KB chunk cost an open/seek/close per chunk (16k of them per GB).
        guard let handle = try? FileHandle(forWritingTo: fileURL) else {
            print("❌ TidalDrop: Could not open destination for writing")
            if didStartDestinationAccess {
                destinationFolder.stopAccessingSecurityScopedResource()
            }
            connection.cancel()
            return
        }
        
        print("🌊 TidalDrop: Starting to receive file data...")
        receiveFileData(
            connection,
            transferId: transferId,
            fileURL: fileURL,
            handle: handle,
            fileSize: metadata.fileSize,
            receivedSoFar: 0,
            securityScopedDestination: didStartDestinationAccess ? destinationFolder : nil
        )
    }
    
    private func receiveFileData(
        _ connection: NWConnection,
        transferId: UUID,
        fileURL: URL,
        handle: FileHandle,
        fileSize: Int64,
        receivedSoFar: Int64,
        securityScopedDestination: URL?
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            
            if let e = error {
                print("❌ TidalDrop: Error receiving file data: \(e)")
                try? handle.close()
                securityScopedDestination?.stopAccessingSecurityScopedResource()
                DispatchQueue.main.async {
                    self.activeTransfers[transferId]?.status = .failed(e.localizedDescription)
                }
                return
            }
            
            if let d = data {
                // Never write past the declared size: the sender is untrusted
                // and the size cap was enforced against the declared value.
                let remaining = fileSize - receivedSoFar
                let chunk = Int64(d.count) > remaining ? d.prefix(Int(remaining)) : d
                do {
                    try handle.write(contentsOf: chunk)
                } catch {
                    print("❌ TidalDrop: Error writing to file: \(error)")
                    try? handle.close()
                    securityScopedDestination?.stopAccessingSecurityScopedResource()
                    DispatchQueue.main.async {
                        self.activeTransfers[transferId]?.status = .failed("Write error: \(error.localizedDescription)")
                    }
                    return
                }
                
                let newReceived = receivedSoFar + Int64(chunk.count)
                let progress = Double(newReceived) / Double(fileSize)
                
                // Log progress every 10%
                let oldPercent = Int((Double(receivedSoFar) / Double(fileSize)) * 10)
                let newPercent = Int(progress * 10)
                if newPercent > oldPercent {
                    print("🌊 TidalDrop: Received \(newReceived)/\(fileSize) bytes (\(Int(progress * 100))%)")
                }
                
                DispatchQueue.main.async {
                    self.activeTransfers[transferId]?.progress = progress
                }
                
                if newReceived < fileSize {
                    self.receiveFileData(
                        connection,
                        transferId: transferId,
                        fileURL: fileURL,
                        handle: handle,
                        fileSize: fileSize,
                        receivedSoFar: newReceived,
                        securityScopedDestination: securityScopedDestination
                    )
                } else {
                    print("✅ TidalDrop: File received completely! Saved to: \(fileURL.path)")
                    try? handle.close()
                    securityScopedDestination?.stopAccessingSecurityScopedResource()
                    self.completeTransfer(transferId: transferId, fileName: fileURL.lastPathComponent, isIncoming: true)
                    connection.cancel()
                }
            } else if isComplete {
                print("⚠️ TidalDrop: Connection completed but only received \(receivedSoFar)/\(fileSize) bytes")
                try? handle.close()
                securityScopedDestination?.stopAccessingSecurityScopedResource()
                DispatchQueue.main.async {
                    self.activeTransfers[transferId]?.status = .failed("Sender disconnected early")
                }
            }
        }
    }
    
    private func completeTransfer(transferId: UUID, fileName: String, isIncoming: Bool) {
        DispatchQueue.main.async {
            self.activeTransfers[transferId]?.status = .completed
        }
        
        // Final notification
        let content = UNMutableNotificationContent()
        content.title = isIncoming ? "TidalDrop Received" : "TidalDrop Sent"
        let folderName = AppState.shared.settings.tidalDropFolder.lastPathComponent
        content.body = isIncoming ? "'\(fileName)' saved to \(folderName)" : "'\(fileName)' sent successfully"
        content.sound = .default
        
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("⚠️ TidalDrop: Failed to send completion notification: \(error.localizedDescription)")
            }
        }
        
        // Auto-clear completed transfer after 10 seconds (increased from 5)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) {
            self.activeTransfers.removeValue(forKey: transferId)
        }
    }
    
    private func notifyTransferStarted(fileName: String, isIncoming: Bool) {
        let content = UNMutableNotificationContent()
        content.title = isIncoming ? "Incoming TidalDrop" : "Sending TidalDrop"
        content.body = isIncoming ? "Receiving '\(fileName)'..." : "Transferring '\(fileName)'..."
        content.sound = .default
        
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("⚠️ TidalDrop: Failed to send start notification: \(error.localizedDescription)")
            }
        }
    }
}
