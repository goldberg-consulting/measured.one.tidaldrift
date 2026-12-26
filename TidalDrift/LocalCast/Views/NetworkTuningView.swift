import SwiftUI

/// Saved settings are applied on host start, never by interrupting a live stream.
struct NetworkTuningView: View {
    private typealias Keys = NetworkTuning.PreferenceKey
    private static let defaults = NetworkTuning.default

    @AppStorage(Keys.enabled) private var enabled = Self.defaults.enabled
    @AppStorage(Keys.adaptive) private var adaptive = Self.defaults.adaptive
    @AppStorage(Keys.rateMbps) private var rate = Self.defaults.rateMbps
    @AppStorage(Keys.burstKB) private var burst = Self.defaults.burstKB
    @AppStorage(Keys.queueMilliseconds) private var queueMilliseconds = Self.defaults.queueMilliseconds
    @AppStorage(Keys.diagnostics) private var diagnostics = Self.defaults.diagnostics
    @ObservedObject private var service = LocalCastService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Network tuning").font(.subheadline).foregroundStyle(.secondary)
            Toggle("Smooth outgoing traffic", isOn: $enabled)
            Text("An optional way to spread video traffic more evenly. Leave it off to use the current sending behavior.")
                .font(.caption).foregroundStyle(.secondary)
            if enabled {
                Picker("Sending limit", selection: $rate) {
                    ForEach([100, 250, 500, 1000, 2500, 10_000], id: \.self) { value in
                        Text("\(value) Mbps").tag(value)
                    }
                }
                Text("Choose a limit above your video bitrate and below your connection's measured speed. This does not change picture quality settings.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Burst size", selection: $burst) {
                    Text("Small · 8 KB").tag(8)
                    Text("Balanced · 16 KB").tag(16)
                    Text("Large · 32 KB").tag(32)
                    Text("Largest · 64 KB").tag(64)
                }
                Picker("Backlog allowance", selection: $queueMilliseconds) {
                    ForEach([50, 100, 200, 500], id: \.self) { value in
                        Text("\(value) ms").tag(value)
                    }
                }
                Text("Limits waiting video. A large individual frame may take longer to send.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Adjust sending speed automatically", isOn: $adaptive)
                Text("Eases the sending speed when the viewer reports incomplete frames, then gradually returns toward your limit.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Collect connection details", isOn: $diagnostics)
            Text("Adds optional send and playback counters. No pop-ups. Collecting details adds some processing work.")
                .font(.caption).foregroundStyle(.secondary)
            if diagnostics {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if let details = service.networkDiagnostics {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Since hosting started")
                            Text("Observed sends: \(details.datagrams)")
                            Text("Local send failures: \(details.localSendFailures)")
                            Text("Media skipped to limit backlog: \(details.skippedMedia)")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Text("Applies the next time hosting starts. On the viewer, reconnect to apply connection details.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Reset network tuning") {
                enabled = Self.defaults.enabled
                adaptive = Self.defaults.adaptive
                rate = Self.defaults.rateMbps
                burst = Self.defaults.burstKB
                diagnostics = Self.defaults.diagnostics
                queueMilliseconds = Self.defaults.queueMilliseconds
            }
            .controlSize(.small)
        }
        .padding(.leading, 8)
    }
}
