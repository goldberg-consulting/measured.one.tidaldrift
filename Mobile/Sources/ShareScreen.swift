import SwiftUI
import ReplayKit
#if canImport(ScreenCaptureKit)
import ScreenCaptureKit
#endif

struct ShareScreen: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var code = ""
    @State private var prepared = false
    @State private var error: String?
    @State private var session: AnyObject?
    @State private var status = "Connecting…"

    private var trimmedAddress: String {
        address.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var password: String {
        code.uppercased().filter { !$0.isWhitespace && $0 != "-" }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label("On your Mac, open TidalDrift’s wave menu and choose Receive iPhone or iPad Screen.", systemImage: "macbook")
                    Text("The Mac can see your entire screen, including notifications. Audio and remote control are off.")
                        .foregroundStyle(.secondary)
                }
                if prepared {
                    #if canImport(ScreenCaptureKit)
                    if #available(iOS 27, *) {
                        Section {
                            Label(status, systemImage: "rectangle.on.rectangle")
                            Button("Stop Sharing", role: .destructive) { stop() }
                        }
                    } else {
                        Section("Tap the broadcast button, then Start Broadcast") {
                            BroadcastPicker().frame(width: 54, height: 54).frame(maxWidth: .infinity)
                            Text("Stop from the recording indicator or Control Center.").font(.footnote)
                            Button("Reset pairing") { stop() }
                        }
                    }
                    #else
                    Section("Tap the broadcast button, then Start Broadcast") {
                        BroadcastPicker().frame(width: 54, height: 54).frame(maxWidth: .infinity)
                        Text("Stop from the recording indicator or Control Center.").font(.footnote)
                        Button("Reset pairing") { stop() }
                    }
                    #endif
                } else {
                    Section("Enter the details shown on the Mac") {
                        TextField("Mac’s IPv4 address", text: $address)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        SecureField("One-time code", text: $code).textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                        if !trimmedAddress.isEmpty && MobileLAN.route(for: trimmedAddress) == nil {
                            Text(MobileLAN.isValidIPv4(trimmedAddress) && !MobileLAN.isPrivateRoutable(trimmedAddress)
                                 ? "Only private LAN or VPN IPv4 addresses are allowed."
                                 : "Enter an address on the same local network or reachable over VPN.")
                                .font(.footnote)
                        }
                        Button("Continue", action: prepare)
                            .disabled(MobileLAN.route(for: trimmedAddress) == nil || password.count != 12 ||
                                      !password.allSatisfy { MobileMirror.alphabet.contains($0) })
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Share My Screen")
            .toolbar {
                if session == nil { Button("Done") { dismiss() } }
            }
            .interactiveDismissDisabled(session != nil)
            .onDisappear { stop() }
        }
    }

    private func prepare() {
        error = nil
        #if canImport(ScreenCaptureKit)
        if #available(iOS 27, *) {
            status = "Connecting…"
            let capture = DisplayCapture()
            capture.changed = { [weak capture] message, ended in
                guard let capture, session === capture else { return }
                if ended { stop(); error = message }
                else { status = message }
            }
            session = capture
            capture.start(address: trimmedAddress, code: password)
        } else if !BroadcastTicket(address: trimmedAddress, code: password).save() {
            error = "Couldn’t prepare the broadcast. Check Keychain signing."
            return
        }
        #else
        if !BroadcastTicket(address: trimmedAddress, code: password).save() {
            error = "Couldn’t prepare the broadcast. Check Keychain signing."
            return
        }
        #endif
        code = ""
        prepared = true
    }

    private func stop() {
        #if canImport(ScreenCaptureKit)
        if #available(iOS 27, *) { (session as? DisplayCapture)?.stop() }
        else { BroadcastTicket.clear() }
        #else
        BroadcastTicket.clear()
        #endif
        session = nil
        prepared = false
    }
}

private struct BroadcastPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView()
        picker.preferredExtension = Bundle.main.bundleIdentifier! + ".broadcast"
        picker.showsMicrophoneButton = false
        return picker
    }
    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

#if canImport(ScreenCaptureKit)
@available(iOS 27, *)
private final class DisplayCapture: NSObject, SCContentSharingPickerObserver, SCStreamOutput, SCStreamDelegate {
    var changed: ((String, Bool) -> Void)?
    private var stream: SCStream?
    private let picker = SCContentSharingPicker.shared
    private lazy var sender = MirrorSender(onReady: { [weak self] in
        DispatchQueue.main.async { self?.present() }
    }, onError: { [weak self] message in
        DispatchQueue.main.async { self?.changed?(message, true) }
    })

    func start(address: String, code: String) { sender.start(address: address, code: code) }

    private func present() {
        guard changed != nil else { return }
        changed?("Choose your screen to begin.", false)
        var configuration = SCContentSharingPickerConfiguration()
        configuration.showsMicrophoneControl = false
        picker.defaultConfiguration = configuration
        picker.add(self)
        picker.isActive = true
        picker.present()
    }

    func stop() {
        changed = nil
        picker.remove(self)
        picker.isActive = false
        sender.stop()
        stream?.stopCapture(completionHandler: nil)
        stream = nil
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                              for stream: SCStream?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.changed != nil else { return }
            guard self.stream == nil else { return }
            let config = SCStreamConfiguration()
            config.capturesAudio = false
            let size = filter.contentRect.size
            if size.width > 0 && size.height > 0 {
                let scale = min(CGFloat(filter.pointPixelScale), 1440 / max(size.width, size.height))
                config.width = Int(size.width * scale)
                config.height = Int(size.height * scale)
            }
            let capture = SCStream(filter: filter, configuration: config, delegate: self)
            self.stream = capture
            do {
                try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.sender.queue)
                capture.startCapture { [weak self] error in
                    DispatchQueue.main.async {
                        if let error { self?.changed?(error.localizedDescription, true) }
                        else { self?.changed?("Sharing with your Mac", false) }
                    }
                }
            } catch { self.end(error.localizedDescription) }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]])?.first
        let orientation = info?[.videoOrientation] as? NSNumber
        sender.enqueue(sampleBuffer, orientation: orientation?.int32Value ?? 1)
    }

    private func end(_ message: String) {
        DispatchQueue.main.async { [weak self] in self?.changed?(message, true) }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        if stream == nil { end("Sharing cancelled.") }
    }
    func contentSharingPickerStartDidFailWithError(_ error: Error) { end(error.localizedDescription) }
    func stream(_ stream: SCStream, didStopWithError error: Error) { end(error.localizedDescription) }
}
#endif
