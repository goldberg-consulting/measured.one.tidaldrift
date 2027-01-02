import Foundation
import Network
import CoreImage
import CoreMedia
import CryptoKit

/// Network state and conversion share a serial queue. Capture callbacks never
/// accumulate pixel buffers while a slow Mac is displaying the previous frame.
final class MirrorSender {
    let queue = DispatchQueue(label: "TidalDrift.mirror", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var connection: NWConnection?
    private var key: SymmetricKey?
    private var sequence: UInt64 = 0
    private var awaitingReply = false
    private var lastReply = Date()
    private var lastSent = Date.distantPast
    private var pending: (CMSampleBuffer, Int32)?
    private var scheduled = false
    private var timer: DispatchSourceTimer?
    private let onError: (String) -> Void
    private let onReady: () -> Void

    init(onReady: @escaping () -> Void = {}, onError: @escaping (String) -> Void) {
        self.onReady = onReady
        self.onError = onError
    }

    func start(address: String, code: String) {
        queue.async { [self] in
            let params = NWParameters.tcp
            let endpoint = NWEndpoint.hostPort(host: .init(address), port: MobileMirror.port)
            guard let route = MobileLAN.route(for: address) else {
                onError("Connect to the same local network as your Mac.")
                return
            }
            guard route.kind == .lan else {
                onError("Share My Screen requires a direct local network connection. VPN routes are not supported.")
                return
            }
            guard MobileLAN.bind(params, to: endpoint, route: route) else {
                onError("Connect to the same local network as your Mac.")
                return
            }
            let link = NWConnection(to: endpoint, using: params)
            connection = link
            lastReply = Date()
            link.start(queue: queue)
            let clock = DispatchSource.makeTimerSource(queue: queue)
            timer = clock
            clock.schedule(deadline: .now() + 1, repeating: 1)
            clock.setEventHandler { [weak self] in
                guard let self else { return }
                let current = MobileLAN.route(for: address)
                if let reason = MobileLAN.routeChangeReason(from: route, to: current) {
                    self.fail(reason)
                    return
                }
                guard current?.kind == .lan else {
                    self.fail("Share My Screen requires a direct local network connection. VPN routes are not supported.")
                    return
                }
                guard Date().timeIntervalSince(self.lastReply) < 12
                else { self.fail("Mac unavailable. Check the address and reopen the receiver."); return }
                if Date().timeIntervalSince(self.lastSent) >= 1 { self.send(Data()) }
            }
            clock.resume()
            let pairing = Pairing()
            link.mirrorWrite(pairing.request)
            link.mirrorRead(93) { [weak self] challenge in
                guard let self, let link = self.connection else { return }
                guard let challenge, let reply = pairing.answer(challenge, password: code) else {
                    self.fail("Couldn’t pair. Check the Mac address and get a new code.")
                    return
                }
                link.mirrorWrite(reply.proof)
                self.key = reply.key
                self.awaitConfirmation()
            }
        }
    }

    private func awaitConfirmation() {
        awaitingReply = true
        connection?.mirrorRead(38) { [weak self] bytes in
            guard let self, let key = self.key else { return }
            guard let bytes, SessionCrypto.decrypt(bytes, using: key) == MobileMirror.confirmation(self.sequence)
            else { self.fail("The Mac ended screen sharing."); return }
            self.lastReply = Date()
            self.awaitingReply = false
            if self.sequence == 0 { self.onReady() }
            self.flush()
        }
    }

    private func send(_ jpeg: Data) {
        guard !awaitingReply, let key, let connection else { return }
        sequence &+= 1
        guard let data = MobileMirror.record(jpeg, sequence: sequence, key: key)
        else { fail("Couldn’t send the screen image."); return }
        lastSent = Date()
        connection.mirrorWrite(data)
        awaitConfirmation()
    }

    // ScreenCaptureKit may deliver no more frames after the final change.
    // Keep the latest sample until the previous frame has been acknowledged.
    // ReplayKit samples instead go directly to capture during the callback.
    func enqueue(_ sample: CMSampleBuffer, orientation: Int32) {
        guard connection != nil, sample.imageBuffer != nil else { return }
        pending = (sample, orientation)
        flush()
    }

    private func flush() {
        guard !scheduled, !awaitingReply, let (sample, orientation) = pending else { return }
        let delay = 0.081 - Date().timeIntervalSince(lastSent)
        if delay > 0 {
            scheduled = true
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.scheduled = false
                self?.flush()
            }
            return
        }
        pending = nil
        capture(sample, orientation: orientation)
    }

    func capture(_ sample: CMSampleBuffer, orientation: Int32) {
        guard key != nil, !awaitingReply, Date().timeIntervalSince(lastSent) >= 0.08,
              let pixels = sample.imageBuffer else { return }
        autoreleasepool {
            let image = CIImage(cvPixelBuffer: pixels).oriented(forExifOrientation: orientation)
            let scale = min(1, 1440 / max(image.extent.width, image.extent.height))
            let resized = image.transformed(by: .init(scaleX: scale, y: scale))
            guard let jpeg = context.jpegRepresentation(of: resized, colorSpace: CGColorSpaceCreateDeviceRGB(),
                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.74])
            else { fail("Screen conversion failed."); return }
            send(jpeg)
        }
    }

    func stop() { queue.async { [self] in close() } }

    private func close() {
        timer?.cancel()
        timer = nil
        connection?.cancel()
        connection = nil
        key = nil
        pending = nil
    }

    private func fail(_ message: String) {
        guard connection != nil else { return }
        close()
        onError(message)
    }
}
