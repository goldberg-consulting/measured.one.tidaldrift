import SwiftUI

struct VPNBanner: View {
    let address: String
    @State private var showRemoteSteps = false

    private var suggestedCIDR: String? {
        MobileLAN.suggestedSubnetCIDR(for: address)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.title3)
                    .foregroundStyle(.teal)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("VPN active · \(address)")
                        .font(.subheadline.bold())
                    Text("No local Macs found while VPN is on. If your Mac is on this Wi-Fi network, check your VPN app’s local network access setting.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            DisclosureGroup("Connecting remotely over VPN", isExpanded: $showRemoteSteps) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Bonjour discovery isn’t forwarded over L3 VPNs. Pick a recent Mac or enter its private home LAN IPv4 address under Connect by address below.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let cidr = suggestedCIDR {
                        Text("For LocalCast, add \(cidr) under Trusted Networks in TidalDrift → Settings → Security on your Mac.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 4)
            }
            .font(.footnote.weight(.medium))
            .tint(.teal)
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}
