enum ConnectionMode: String, CaseIterable, Equatable, Codable, Identifiable {
    case metal
    case screenSharing

    var id: String { rawValue }

    var title: String {
        switch self {
        case .metal: return "LocalCast"
        case .screenSharing: return "Screen Sharing"
        }
    }

    var detailTitle: String {
        switch self {
        case .metal: return "LocalCast"
        case .screenSharing: return "Screen Sharing (VNC)"
        }
    }

    var systemImage: String {
        switch self {
        case .metal: return "water.waves"
        case .screenSharing: return "display"
        }
    }

    var defaultPort: UInt16 {
        switch self {
        case .metal: return 5904
        case .screenSharing: return 5900
        }
    }
}
