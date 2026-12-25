import SwiftUI
import Network
import CryptoKit
import ImageIO

@MainActor
final class MobileReceiver: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = MobileReceiver()
    @Published var message = ""
    @Published var image: CGImage?
    @Published var address = ""
    @Published var code = ""
    private var window: NSWindow?
    private var listener: NWListener?
    private var peer: NWConnection?
    private var timer: Timer?
    private var expiry = Date()
    private let worker = DispatchQueue(label: "TidalDrift.mobile.receiver", qos: .userInitiated)

    func show() {
        if window == nil {
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 510, height: 650),
                                 styleMask: [.titled, .resizable, .closable, .miniaturizable],
                                 backing: .buffered, defer: false)
            panel.title = "TidalDrift • iPhone & iPad"
            panel.contentView = NSHostingView(rootView: MobileReceiverView(receiver: self))
            panel.minSize = NSSize(width: 390, height: 410)
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            panel.center()
            window = panel
            listen()
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        stop()
        window = nil
    }

    func stop(_ reason: String = "Screen sharing ended.") {
        timer?.invalidate()
        timer = nil
        listener?.cancel()
        listener = nil
        peer?.cancel()
        peer = nil
        image = nil
        address = ""
        code = ""
        message = reason
    }

    func listen() {
        stop("Opening receiver…")
        guard let route = MetalTrust.shared.current, !route.tunnel else {
            message = "Trust your Wi-Fi or Ethernet network in Metal Streaming settings first."
            return
        }
        let parameters = NWParameters.tcp
        route.bind(parameters, listener: true, port: MobileMirror.port)
        guard let server = try? NWListener(using: parameters) else {
            message = "Couldn’t open TCP port 5907."
            return
        }
        listener = server
        expiry = Date().addingTimeInterval(180)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if MetalTrust.shared.current != route {
                    self.stop("The trusted network changed.")
                } else if Date() >= self.expiry {
                    self.stop("Connection expired. Generate a new code to retry.")
                }
            }
        }
        server.stateUpdateHandler = { [weak self, weak server] state in
            MainActor.assumeIsolated {
                guard let self, let server, self.listener === server else { return }
                switch state {
                case .ready:
                    self.address = route.source
                    self.code = MobileMirror.invitation()
                    self.message = "In TidalDrift on your device, choose Share My Screen and enter these details."
                case .failed(let error): self.stop(error.localizedDescription)
                default: break
                }
            }
        }
        server.newConnectionHandler = { [weak self, weak server] link in
            MainActor.assumeIsolated {
                guard let self, let server, self.listener === server, self.peer == nil,
                      !self.code.isEmpty, MetalTrust.shared.current == route,
                      case .hostPort(.ipv4(let ip), _) = link.endpoint,
                      route.allows(ip.debugDescription) else { link.cancel(); return }
                self.peer = link
                self.expiry = Date().addingTimeInterval(12)
                link.start(queue: .main)
                self.authenticate(link)
            }
        }
        server.start(queue: .main)
    }

    private func authenticate(_ link: NWConnection) {
        link.mirrorRead(33) { [weak self] request in
            guard let self, self.peer === link else { return }
            guard let request else { self.stop("Device disconnected."); return }
            let password = self.code
            self.worker.async {
                let challenge = HostPairing(request: request, password: password, from: link.endpoint)
                DispatchQueue.main.async {
                    guard self.peer === link else { return }
                    guard let challenge else { self.stop("Invalid pairing request."); return }
                    link.mirrorWrite(challenge.payload)
                    link.mirrorRead(36) { proof in
                        guard self.peer === link else { return }
                        guard let proof, challenge.isCurrent(for: link.endpoint), challenge.verifies(proof)
                        else { self.stop("Pairing failed. Generate a new code to retry."); return }
                        self.listener?.cancel()
                        self.listener = nil
                        self.code = ""
                        self.message = "Connected. Approve screen sharing on your device."
                        self.next(link, key: challenge.key, sequence: 0)
                    }
                }
            }
        }
    }

    private func next(_ link: NWConnection, key: SymmetricKey, sequence: UInt64) {
        expiry = Date().addingTimeInterval(12)
        guard let ack = SessionCrypto.encrypt(MobileMirror.confirmation(sequence), using: key)
        else { stop(); return }
        link.mirrorWrite(ack)
        link.mirrorRead(4) { [weak self] header in
            guard let self, self.peer === link else { return }
            guard let header, let count = MobileMirror.length(header) else { self.stop(); return }
            link.mirrorRead(count) { [weak self] record in
                guard let self, self.peer === link else { return }
                guard let record else { self.stop(); return }
                self.worker.async {
                    let number = sequence &+ 1
                    let bytes = MobileMirror.frame(record, sequence: number, key: key)
                    let frame = bytes.flatMap(Self.decode)
                    DispatchQueue.main.async {
                        guard self.peer === link else { return }
                        if let frame {
                            self.image = frame
                        } else if bytes?.isEmpty != true {
                            self.stop("Invalid screen image."); return
                        }
                        self.next(link, key: key, sequence: number)
                    }
                }
            }
        }
    }

    nonisolated private static func decode(_ data: Data) -> CGImage? {
        guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, (1...1442).contains(w),
              let h = props[kCGImagePropertyPixelHeight] as? Int, (1...1442).contains(h) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}

private struct MobileReceiverView: View {
    @ObservedObject var receiver: MobileReceiver
    var body: some View {
        VStack(spacing: 16) {
            if let frame = receiver.image {
                Image(decorative: frame, scale: 1).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black)
                Label("Encrypted • View only", systemImage: "lock.fill")
            } else {
                Image(systemName: "iphone.gen3.radiowaves.left.and.right").font(.largeTitle).foregroundColor(.teal)
                Text("Receive a screen").font(.title.bold())
                Text(receiver.message).multilineTextAlignment(.center).frame(maxWidth: 320)
                if !receiver.code.isEmpty {
                    Text(receiver.address).font(.title3.monospaced()).textSelection(.enabled)
                    Text(receiver.code).font(.title.monospaced().bold()).privacySensitive()
                    Text("One-time code • Valid for 3 minutes").foregroundColor(.secondary)
                }
            }
            if receiver.address.isEmpty {
                Button("Try Again") { receiver.listen() }
            } else {
                Button("Stop Receiving", role: .destructive) { receiver.stop() }
            }
        }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
