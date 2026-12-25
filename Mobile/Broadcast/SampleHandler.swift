import ReplayKit

final class SampleHandler: RPBroadcastSampleHandler {
    private lazy var sender = MirrorSender { [weak self] reason in self?.fail(reason) }
    private var paused = false

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        guard let ticket = BroadcastTicket.take() else {
            fail("Open TidalDrift and choose Share My Screen first.")
            return
        }
        sender.start(address: ticket.address, code: ticket.code)
    }

    override func broadcastPaused() { paused = true }
    override func broadcastResumed() { paused = false }
    override func broadcastFinished() { sender.stop() }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with type: RPSampleBufferType) {
        guard !paused, type == .video else { return }
        let orientation = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString,
                                          attachmentModeOut: nil) as? NSNumber
        sender.queue.sync { sender.capture(sampleBuffer, orientation: orientation?.int32Value ?? 1) }
    }

    private func fail(_ reason: String) {
        finishBroadcastWithError(NSError(domain: "TidalDrift", code: 1,
            userInfo: [NSLocalizedDescriptionKey: reason]))
    }
}
