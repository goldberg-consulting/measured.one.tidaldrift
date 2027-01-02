import Foundation
import Network
import CoreMedia
import CoreVideo

// This test executable substitutes loopback-only network policy for both apps.
// It compiles the actual receiver, sender and handshake without opening a window.
enum MobileLAN {
    struct Route: Equatable {
        enum Kind: Equatable {
            case lan
            case vpn
        }
        let source: String
        let interfaceName: String
        let kind: Kind
    }

    static func route(for ip: String) -> Route? {
        if ip == "127.0.0.1" {
            return Route(source: ip, interfaceName: "lo0", kind: .lan)
        }
        if ip == "10.8.0.5" {
            return Route(source: "10.8.0.2", interfaceName: "utun3", kind: .vpn)
        }
        return nil
    }

    static func sharingRoute(for ip: String) -> Route? { route(for: ip) }

    static func source(for ip: String) -> String? { route(for: ip)?.source }

    static func bind(_ params: NWParameters, to endpoint: NWEndpoint, route: Route) -> Bool {
        route.kind == .lan && endpoint == .hostPort(host: "127.0.0.1", port: MobileMirror.port)
    }

    static func bind(_ params: NWParameters, to endpoint: NWEndpoint) -> Bool {
        endpoint == .hostPort(host: "127.0.0.1", port: MobileMirror.port)
    }

    static func routeChangeReason(from previous: Route, to current: Route?) -> String? {
        guard let current else { return "Local network changed." }
        guard previous != current else { return nil }
        return "Local network route changed."
    }

    struct RouteMonitor {
        let initialRoute: Route
        mutating func check(for ip: String, preferLAN: Bool = false) -> String? {
            MobileLAN.routeChangeReason(from: initialRoute, to: MobileLAN.sharingRoute(for: ip))
        }
    }
}

struct MetalTrust: Equatable {
    static let shared = MetalTrust()
    var current: Self? { self }
    let tunnel = false
    var network: Self { self }
    var lan: Self { self }
    let source = "127.0.0.1"
    func contains(_ peer: String) -> Bool { peer == source }
    func allows(_ peer: String) -> Bool { peer == source }
    func bind(_ params: NWParameters, listener: Bool, port: NWEndpoint.Port) {
        params.requiredLocalEndpoint = .hostPort(host: .init(source), port: port)
    }
}

@main
struct MirrorLoopback {
    static func sample() throws -> CMSampleBuffer {
        var buffer: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA,
                                         nil, &buffer) == kCVReturnSuccess)
        let pixels = buffer!
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels)!, 255, CVPixelBufferGetBytesPerRow(pixels) * 180)
        CVPixelBufferUnlockBaseAddress(pixels, [])
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        return try CMSampleBuffer(imageBuffer: pixels, formatDescription: CMVideoFormatDescription(imageBuffer: pixels),
                                  sampleTiming: timing)
    }

    @MainActor static func main() async throws {
        // Verify MirrorSender rejects VPN-routed targets before attempting a connection.
        var vpnError: String?
        let vpnRejected = DispatchSemaphore(value: 0)
        let vpnSender = MirrorSender(onError: { message in
            vpnError = message
            vpnRejected.signal()
        })
        vpnSender.start(address: "10.8.0.5", code: "ABCDEFGHJKLM")
        precondition(vpnRejected.wait(timeout: .now() + 2) == .success, "Expected VPN rejection callback")
        precondition(vpnError?.contains("VPN") == true, "Expected VPN rejection reason, got: \(vpnError ?? "nil")")

        let receiver = MobileReceiver.shared
        receiver.listen()
        defer { receiver.stop() }
        for _ in 0..<100 where receiver.code.isEmpty { try await Task.sleep(nanoseconds: 30_000_000) }
        precondition(receiver.code.count == 12, receiver.message)
        let sender = MirrorSender(onError: { fatalError($0) })
        sender.start(address: receiver.address, code: receiver.code)
        let sample = try sample()
        for _ in 0..<100 where !receiver.code.isEmpty { try await Task.sleep(nanoseconds: 30_000_000) }
        for orientation in [1, 6] {
            let width = orientation == 1 ? 320 : 180
            sender.queue.sync { sender.enqueue(sample, orientation: Int32(orientation)) }
            for _ in 0..<200 where receiver.image?.width != width {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            precondition(receiver.image?.width == width && receiver.code.isEmpty, receiver.message)
        }
        sender.stop()
        for _ in 0..<50 where receiver.image != nil { try await Task.sleep(nanoseconds: 40_000_000) }
        precondition(receiver.image == nil)
        print("Encrypted screen loopback, rotation and disconnect passed")
    }
}
