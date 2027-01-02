import SwiftUI

struct AddDeviceSheet: View {
    var viewModel: DashboardViewModel?
    var onClose: (() -> Void)?
    @ObservedObject var discoveryService = NetworkDiscoveryService.shared
    @Environment(\.dismiss) var dismiss
    
    @State private var deviceName: String = ""
    @State private var ipAddress: String = ""
    @State private var port: String = "5900"
    @State private var services: Set<DiscoveredDevice.ServiceType> = [.screenSharing]
    @State private var validationError: String?
    @State private var validationSuccess: String?
    @State private var isScanningIP = false

    init(viewModel: DashboardViewModel? = nil, onClose: (() -> Void)? = nil) {
        self.viewModel = viewModel
        self.onClose = onClose
    }

    private func closeSheet() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }
    
    var body: some View {
        VStack(spacing: 12) {
            header
            ScrollView {
                VStack(spacing: 14) {
                    form
                    scanSection
                    #if DEBUG
                    loopbackSection
                    #endif
                }
                .padding(2)
            }
            
            if let error = validationError {
                errorView(error)
            }
            
            if let success = validationSuccess {
                successView(success)
            }
            
            buttons
        }
        .padding(18)
        .frame(width: 420, height: 470)
    }
    
    private var header: some View {
        VStack(spacing: 4) {
            Label("Add Device", systemImage: "network")
                .font(.title2)
                .fontWeight(.semibold)
            
            Text("Save an IP address even when the device is offline.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
    }
    
    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Device Name")
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                TextField("e.g., Office iMac", text: $deviceName)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Device name")
            }
            
            VStack(alignment: .leading, spacing: 6) {
                Text("IP Address")
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                TextField("e.g., 192.168.1.100", text: $ipAddress)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("IP address")
            }
            
            VStack(alignment: .leading, spacing: 6) {
                Text("Services")
                    .font(.caption)
                    .foregroundColor(.secondary)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 2), spacing: 8) {
                    ForEach(ManualDevice.choices, id: \.self) { service in
                        Toggle(service.displayName, isOn: Binding(
                            get: { services.contains(service) },
                            set: { selected in
                                if selected { services.insert(service) } else { services.remove(service) }
                            }
                        ))
                        .toggleStyle(.checkbox)
                    }
                }
            }
            if services.contains(.screenSharing) {
                HStack {
                    Text("Screen Sharing port")
                    TextField("5900", text: $port)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                        .accessibilityLabel("Screen Sharing port")
                }
            }
        }
    }
    
    private var scanSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Quick Actions")
                .font(.caption)
                .foregroundColor(.secondary)
            
            HStack(spacing: 12) {
                Button {
                    scanSpecificIP()
                } label: {
                    HStack {
                        if isScanningIP {
                            ProgressView()
                                .scaleEffect(0.7)
                        } else {
                            Image(systemName: "magnifyingglass")
                        }
                        Text("Scan IP")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(ipAddress.isEmpty || isScanningIP || discoveryService.isScanningSubnet)
                
                Button {
                    scanSubnet()
                } label: {
                    HStack {
                        if discoveryService.isScanningSubnet {
                            ProgressView()
                                .scaleEffect(0.7)
                        } else {
                            Image(systemName: "network")
                        }
                        Text("Scan Subnet")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(discoveryService.isScanningSubnet || isScanningIP)
            }
            
            if discoveryService.isScanningSubnet {
                VStack(spacing: 4) {
                    ProgressView(value: discoveryService.scanProgress)
                        .progressViewStyle(.linear)
                    Text("Scanning network... \(Int(discoveryService.scanProgress * 100))%")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }
    
    private func errorView(_ error: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            
            Text(error)
                .font(.caption)
                .foregroundColor(.orange)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.orange.opacity(0.1))
        )
    }
    
    private func successView(_ message: String) -> some View {
        HStack {
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
            
            Text(message)
                .font(.caption)
                .foregroundColor(.green)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.green.opacity(0.1))
        )
    }
    
    private var loopbackSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Development")
                .font(.caption)
                .foregroundColor(.secondary)

            Button {
                NetworkDiscoveryService.shared.addManualDevice(
                    name: "Loopback (This Mac)",
                    ipAddress: "127.0.0.1",
                    port: Int(LocalCastConfiguration.hostPort),
                    services: [.screenSharing, .localCast]
                )
                closeSheet()
            } label: {
                HStack {
                    Image(systemName: "arrow.triangle.2.circlepath")
                    Text("Add Loopback Device")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.purple.opacity(0.1))
        )
    }

    private var buttons: some View {
        HStack {
            Button("Cancel") {
                closeSheet()
            }
            .buttonStyle(.bordered)
            
            Spacer()
            
            Button("Add Device") {
                addDevice()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || ipAddress.isEmpty || services.isEmpty)
        }
    }
    
    private func scanSpecificIP() {
        guard NetworkUtils.lanInterfaces().contains(where: { $0.contains(ipAddress) }) else {
            validationError = "Scanning requires an IPv4 address on your Wi-Fi or Ethernet network."
            validationSuccess = nil
            return
        }
        
        isScanningIP = true
        validationError = nil
        validationSuccess = nil
        
        Task {
            if let viewModel {
                await viewModel.scanSpecificIP(ipAddress)
            } else {
                await NetworkDiscoveryService.shared.scanIPForAllServices(ipAddress)
            }
            
            await MainActor.run {
                isScanningIP = false
                // Check if device was found
                if discoveryService.discoveredDevices.contains(where: { $0.ipAddress == ipAddress }) {
                    validationSuccess = "Found services at \(ipAddress)! Device added to list."
                    // Auto-fill name if empty
                    if deviceName.isEmpty {
                        deviceName = "Mac at \(ipAddress)"
                    }
                } else {
                    validationError = "No screen sharing or file sharing found at \(ipAddress)"
                }
            }
        }
    }
    
    private func scanSubnet() {
        // Get local IP to determine subnet
        guard let localIP = NetworkUtils.getLocalIPAddress() else { return }
        
        Task {
            if let viewModel {
                await viewModel.scanSubnet(baseIP: localIP)
            } else {
                await NetworkDiscoveryService.shared.scanSubnet(baseIP: localIP)
            }
        }
    }
    
    private func addDevice() {
        validationSuccess = nil
        let address = ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard NetworkUtils.isValidIPAddress(address), !NetworkUtils.localNetworkAddresses().contains(where: { $0.address == address }) else {
            validationError = "Enter another device’s IP address."
            return
        }

        let rawPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = services.contains(.screenSharing) && !rawPort.isEmpty ? Int(rawPort) : 5900
        guard let parsed, (1...65535).contains(parsed) else {
            validationError = "Enter a Screen Sharing port between 1 and 65535."
            return
        }
        discoveryService.addManualDevice(name: deviceName, ipAddress: address, port: parsed, services: services)
        closeSheet()
    }
}

struct AddDeviceSheet_Previews: PreviewProvider {
    static var previews: some View {
        AddDeviceSheet(viewModel: DashboardViewModel())
    }
}
