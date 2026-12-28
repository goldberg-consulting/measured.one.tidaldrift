import Foundation
import Combine

struct LocalCastConfiguration: Codable {
    enum QualityPreset: String, CaseIterable, Codable {
        case ultra      // 100 Mbps, native resolution, 60fps
        case high       // 50 Mbps, native resolution, 60fps
        case balanced   // 30 Mbps, native resolution, 30fps
        case low        // 15 Mbps, 75% resolution, 30fps
    }
    
    enum Codec: String, CaseIterable, Codable {
        case h264       // Wider compatibility, faster encode
        case hevc       // Better compression, newer Macs only
    }

    enum ColorMode: String, CaseIterable, Codable {
        case auto
        case standard8Bit
        case highColor10Bit
        case chroma42210Bit

        var displayName: String {
            switch self {
            case .auto: return "Auto (Low-Latency Main10)"
            case .standard8Bit: return "8-bit 4:2:0 (Standard)"
            case .highColor10Bit: return "10-bit 4:2:0 (Main10)"
            case .chroma42210Bit: return "10-bit 4:2:2 (Sharp Text, +Latency)"
            }
        }
    }

    /// Capture, encode, and presentation color gamut / dynamic range mode.
    /// Defaults to `.srgb` to preserve existing color behavior; `.displayP3`
    /// unlocks wide-gamut colors and `.hdr10` opts into BT.2020 PQ on macOS 15+.
    enum ColorSpaceMode: String, CaseIterable, Codable, Sendable {
        case srgb
        case displayP3
        case hdr10

        var displayName: String {
            switch self {
            case .srgb: return "sRGB (Standard)"
            case .displayP3: return "Display P3 (Wide Gamut)"
            case .hdr10: return "HDR10 (BT.2020 PQ)"
            }
        }
    }

    enum LatencyMode: String, CaseIterable, Codable {
        case smooth
        case balanced
        case low

        var displayName: String {
            switch self {
            case .smooth: return "Smooth"
            case .balanced: return "Balanced"
            case .low: return "Low Latency"
            }
        }
    }

    /// Transport tuning profile. Resilient is the Wi-Fi tuned behavior (paced
    /// sends, tight keyframe cap, narrow reassembly window). Fast LAN drops the
    /// pacing and widens limits for a clean wired link. Auto starts resilient and
    /// promotes to Fast LAN when telemetry shows a low-RTT, loss-free path.
    /// Controls whether macOS Space-switching and Mission Control shortcuts
    /// (`Control + Left/Right/Up`) stay on the local Mac or forward to the
    /// remote host while the Metal viewer captures input. When kept local,
    /// `Control + Shift + Left/Right/Up` forwards clean `Control + Left/Right/Up`
    /// to the remote host.
    enum SpacesShortcutMode: String, CaseIterable, Codable, Sendable {
        case localAlways
        case localInFullScreen
        case remoteAlways

        var displayName: String {
            switch self {
            case .localAlways: return "Switch this Mac"
            case .localInFullScreen: return "Switch this Mac (Full Screen only)"
            case .remoteAlways: return "Send to remote Mac"
            }
        }

        func keepsSpacesShortcutsLocal(isFullScreen: Bool) -> Bool {
            switch self {
            case .localAlways: return true
            case .localInFullScreen: return isFullScreen
            case .remoteAlways: return false
            }
        }
    }

    enum TransportProfile: String, CaseIterable, Codable {
        case auto
        case resilient
        case fastLAN

        var displayName: String {
            switch self {
            case .auto: return "Auto"
            case .resilient: return "Resilient (Wi-Fi)"
            case .fastLAN: return "Fast LAN"
            }
        }
    }
    
    var qualityPreset: QualityPreset = .ultra
    /// HEVC is the preferred Mac-to-Mac codec: it is hardware accelerated via
    /// VideoToolbox on modern Macs and uses fewer bits than H.264 at similar
    /// visual quality. The encoder falls back to H.264 if HEVC setup fails.
    var codec: Codec = .hevc
    /// Negotiated bit depth and chroma subsampling when streaming HEVC.
    /// Defaults to `.chroma42210Bit` (10-bit 4:2:2 / Main42210) for sharp text
    /// chroma, automatically stepping down to Main10 (10-bit 4:2:0) or 8-bit
    /// 4:2:0 when either Mac lacks hardware support.
    var colorMode: ColorMode = .chroma42210Bit
    /// Capture, encode, and presentation color gamut / dynamic range. Defaults
    /// to `.srgb` for exact backward compatibility; `.displayP3` enables wide
    /// gamut and `.hdr10` enables BT.2020 PQ on macOS 15+.
    var colorSpaceMode: ColorSpaceMode = .srgb
    var targetFrameRate: Int = 60
    /// On by default (matching the settings UI and the service fallback). The
    /// controller only steps bitrate down in response to reported loss and
    /// climbs back on clean windows, so on a clean 10GbE link it sits at the
    /// ceiling and costs nothing.
    var adaptiveQuality: Bool = true
    /// When false (default), the host omits its cursor from the capture and the
    /// pointer the viewer sees is the local macOS cursor, so pointer motion
    /// never round-trips the capture/encode/decode pipeline. Enable to
    /// composite the host cursor into the stream (view-only sessions where the
    /// client follows the host user's pointer).
    var captureCursor: Bool = false
    var captureAudio: Bool = false  // Future

    /// User override for the capture's longest-edge dimension in pixels. 0 means
    /// "use quality tuning"; -1 means native. Defaults to 5120 (5K / Ultrawide)
    /// so large and ultrawide panels (e.g. 5120x1440 or 5120x2880) capture at
    /// full detail without shrinking. Aspect ratio is always preserved.
    var maxDimensionOverride: Int = 5120

    /// Opt-in: attach a temporary CGVirtualDisplay matching the viewer's native
    /// backing pixel resolution, HiDPI density, and refresh rate for 1:1 text
    /// clarity without double scaling. Torn down when the viewer leaves.
    var matchViewerDisplay: Bool = false

    /// Region-aware streaming (experimental): send only changed screen regions as
    /// lossless tiles, falling back to full-frame video on large changes.
    var regionAware: Bool = false
    /// Older saved configurations omit this key. A nil value enables the
    /// detail pass only when region-aware streaming is active.
    var refineEdges: Bool? = true

    /// Forward error correction over UDP video fragments. Adds two parity
    /// packets per 16 fragments so the client can recover up to two lost
    /// fragments per block (including the final short fragment) without a
    /// retransmit. Enabled by default for Wi-Fi resilience; automatically
    /// bypassed when the Auto transport profile promotes to Fast LAN.
    var forwardErrorCorrection: Bool = true

    /// Thermal throttling: when macOS reports fair or higher thermal pressure,
    /// the host steps the stream's frame rate and bitrate down on display-harmonic
    /// steps (60 fps / 75% at fair, 30 fps / half bitrate at serious, 15 fps /
    /// quarter bitrate at critical) and restores them when the machine cools.
    /// Host-side and safe to update live.
    var thermalThrottle: Bool = true

    /// Client-side presentation policy. Balanced (default) measures arriving
    /// frame cadence and recovers cleanly after display stalls; Low Latency
    /// shows the newest picture immediately; Smooth adds extra cushion for
    /// jittery links. When unset in defaults, Fast LAN auto-selects `.low`.
    var latencyMode: LatencyMode = .balanced

    /// Opt-in viewer-side presentation mode that disables V-Sync waiting
    /// (`displaySyncEnabled = false`) on >=120 Hz or VRR displays to shave
    /// 4-8 ms of presentation latency. Stays V-Synced on fixed <120 Hz panels.
    var immediatePresent: Bool = false

    /// Transport tuning profile. Defaults to Auto, which selects Fast LAN
    /// behavior on a measured fast wired link and Resilient otherwise.
    var transportProfile: TransportProfile = .auto
    
    /// Optional for decoding configurations saved before network tuning existed.
    var networkTuning: NetworkTuning? = nil

    // Security
    var requireAuthentication: Bool = true
    var inputRateLimit: Int = 0    // events per second, 0 = unlimited (authenticated LAN default)
    
    // Derived properties
    var bitrateMbps: Int {
        switch qualityPreset {
        case .ultra: return 100
        case .high: return 50
        case .balanced: return 30
        case .low: return 15
        }
    }
    
    var scaleFactor: CGFloat {
        qualityPreset == .low ? 0.75 : 1.0
    }

    /// Bitrate ceiling for the Fast LAN transport profile. A wired 10GbE link is
    /// not bandwidth constrained, so target well above the Wi-Fi tuned preset to
    /// keep the image sharp. Never lower than the preset's own bitrate.
    ///
    /// 150 is the proven default: raising this to 250 made unpaced keyframe
    /// bursts large enough that switch/NIC buffers shed fragments and the
    /// viewer never got a decodable keyframe (blank window, endless keyframe
    /// requests). Large frames are now micro-paced even in Fast LAN, so users
    /// who want more can push 200-400 via the manual bitrate override.
    var fastLANBitrateMbps: Int {
        max(bitrateMbps, 150)
    }
    
    /// Maximum capture dimension (longest edge). A user override (if set) wins;
    /// otherwise higher quality presets allow larger captures to preserve detail
    /// on high-DPI / large displays.
    var maxCaptureDimension: Int {
        if maxDimensionOverride == -1 { return Int.max }
        if maxDimensionOverride > 0 { return min(max(maxDimensionOverride, 640), 8192) & ~1 }
        switch qualityPreset {
        case .ultra: return 3840    // Up to 4K
        case .high: return 2560     // Up to 1440p
        case .balanced: return 1920 // 1080p
        case .low: return 1280      // 720p
        }
    }

    /// Resolution-cap choices: `0` follows quality, `-1` is native resolution.
    /// Aspect ratio is always
    /// preserved; the value caps the longest edge.
    static let captureDimensionOptions: [(label: String, value: Int)] = [
        ("Automatic (quality)", 0),
        ("Native", -1),
        ("720p (1280)", 1280),
        ("1080p (1920)", 1920),
        ("1440p (2560)", 2560),
        ("4K (3840)", 3840),
        ("5K / Ultrawide (5120)", 5120),
    ]
    
    /// VideoToolbox quality hint. The maximum value still allows lossy compression.
    var encoderQuality: Float {
        switch qualityPreset {
        case .ultra: return 0.92
        case .high: return 0.80
        case .balanced: return 0.70
        case .low: return 0.55
        }
    }
    
    /// Preset choices for the input rate-limit picker in settings UI.
    static let inputRateLimitOptions: [Int] = [120, 240, 500, 1000, 0]
    
    static let `default` = LocalCastConfiguration()

    // MARK: - UserDefaults preferences

    enum PreferenceKey {
        static let quality = "localCastQuality"
        static let codec = "localCastCodec"
        static let colorMode = "localCastColorMode"
        static let colorSpaceMode = "localCastColorSpaceMode"
        static let maxDimension = "localCastMaxDimension"
        static let autoHost = "localCastAutoHost"
        static let matchViewerDisplay = "localCastMatchViewerDisplay"
        static let inputRateLimit = "localCastInputRateLimit"
        static let adaptive = "localCastAdaptive"
        static let forwardErrorCorrection = "localCastFEC"
        static let thermalThrottle = "localCastThermalThrottle"
        static let captureCursor = "localCastCaptureCursor"
        static let transportProfile = "localCastTransportProfile"
        static let dropToNewest = "localCastDropToNewest"
        static let lossRecovery = "localCastLossRecovery"
        static let latencyMode = "localCastLatencyMode"
        static let immediatePresent = "localCastImmediatePresent"
        static let regionAware = "localCastRegionAware"
        static let refineEdges = "localCastRefineEdges"
        static let spacesShortcutMode = "localCastSpacesShortcutMode"
    }

    static let defaultAutoHost = true
    static let defaultDropToNewest = true
    static let defaultLossRecovery = true
    static let defaultImmediatePresent = false
    static let defaultSpacesShortcutMode: SpacesShortcutMode = .localAlways

    static func autoHostEnabled(in defaults: UserDefaults = .standard) -> Bool {
        loadBool(PreferenceKey.autoHost, default: defaultAutoHost, from: defaults)
    }
    static func spacesShortcutMode(in defaults: UserDefaults = .standard) -> SpacesShortcutMode {
        loadEnum(PreferenceKey.spacesShortcutMode, default: defaultSpacesShortcutMode, from: defaults)
    }
    static func dropToNewestEnabled(in defaults: UserDefaults = .standard) -> Bool {
        loadBool(PreferenceKey.dropToNewest, default: defaultDropToNewest, from: defaults)
    }
    static func lossRecoveryEnabled(in defaults: UserDefaults = .standard) -> Bool {
        loadBool(PreferenceKey.lossRecovery, default: defaultLossRecovery, from: defaults)
    }
    static func forwardErrorCorrectionEnabled(in defaults: UserDefaults = .standard) -> Bool {
        loadBool(PreferenceKey.forwardErrorCorrection, default: Self.default.forwardErrorCorrection, from: defaults)
    }
    static func immediatePresentEnabled(in defaults: UserDefaults = .standard) -> Bool {
        loadBool(PreferenceKey.immediatePresent, default: defaultImmediatePresent, from: defaults)
    }
    static func latencyMode(in defaults: UserDefaults = .standard) -> LatencyMode {
        loadEnum(PreferenceKey.latencyMode, default: Self.default.latencyMode, from: defaults)
    }
    static func explicitLatencyMode(in defaults: UserDefaults = .standard) -> LatencyMode? {
        defaults.string(forKey: PreferenceKey.latencyMode).flatMap(LatencyMode.init(rawValue:))
    }
    static func effectiveLatencyMode(fastLANActive: Bool, explicitChoice: LatencyMode?) -> LatencyMode {
        explicitChoice ?? (fastLANActive ? .low : Self.default.latencyMode)
    }
    static func effectiveLatencyMode(fastLANActive: Bool, in defaults: UserDefaults = .standard) -> LatencyMode {
        effectiveLatencyMode(fastLANActive: fastLANActive, explicitChoice: explicitLatencyMode(in: defaults))
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        let base = Self.default
        var config = base
        config.qualityPreset = loadEnum(PreferenceKey.quality, default: base.qualityPreset, from: defaults)
        config.codec = loadEnum(PreferenceKey.codec, default: base.codec, from: defaults)
        config.colorMode = loadEnum(PreferenceKey.colorMode, default: base.colorMode, from: defaults)
        config.colorSpaceMode = loadEnum(PreferenceKey.colorSpaceMode, default: base.colorSpaceMode, from: defaults)
        config.requireAuthentication = true
        config.inputRateLimit = loadInt(PreferenceKey.inputRateLimit, default: base.inputRateLimit, from: defaults)
        config.adaptiveQuality = loadBool(PreferenceKey.adaptive, default: base.adaptiveQuality, from: defaults)
        config.maxDimensionOverride = loadInt(PreferenceKey.maxDimension, default: base.maxDimensionOverride, from: defaults)
        config.matchViewerDisplay = loadBool(PreferenceKey.matchViewerDisplay, default: base.matchViewerDisplay, from: defaults)
        config.regionAware = loadBool(PreferenceKey.regionAware, default: base.regionAware, from: defaults)
        config.refineEdges = loadBool(PreferenceKey.refineEdges, default: base.refineEdges ?? true, from: defaults)
        config.forwardErrorCorrection = forwardErrorCorrectionEnabled(in: defaults)
        config.captureCursor = loadBool(PreferenceKey.captureCursor, default: base.captureCursor, from: defaults)
        config.networkTuning = NetworkTuning.load(from: defaults)
        config.thermalThrottle = loadBool(PreferenceKey.thermalThrottle, default: base.thermalThrottle, from: defaults)
        config.latencyMode = latencyMode(in: defaults)
        config.immediatePresent = immediatePresentEnabled(in: defaults)
        config.transportProfile = loadEnum(PreferenceKey.transportProfile, default: base.transportProfile, from: defaults)
        return config
    }

    static func resetDefaults(in defaults: UserDefaults = .standard) {
        let keys = [
            PreferenceKey.quality, PreferenceKey.codec, PreferenceKey.colorMode, PreferenceKey.colorSpaceMode,
            PreferenceKey.maxDimension, PreferenceKey.autoHost, HeadlessDisplayPolicy.preferenceKey,
            PreferenceKey.matchViewerDisplay, PreferenceKey.inputRateLimit, PreferenceKey.adaptive,
            PreferenceKey.forwardErrorCorrection, PreferenceKey.thermalThrottle, PreferenceKey.captureCursor,
            PreferenceKey.transportProfile, PreferenceKey.dropToNewest, PreferenceKey.lossRecovery,
            PreferenceKey.latencyMode, PreferenceKey.immediatePresent, PreferenceKey.regionAware,
            PreferenceKey.refineEdges, PreferenceKey.spacesShortcutMode
        ]
        keys.forEach { defaults.removeObject(forKey: $0) }
        NetworkTuning.resetDefaults(in: defaults)
    }

    private static func loadEnum<T: RawRepresentable>(_ key: String, default defaultValue: T, from defaults: UserDefaults) -> T where T.RawValue == String {
        defaults.string(forKey: key).flatMap(T.init(rawValue:)) ?? defaultValue
    }

    private static func loadBool(_ key: String, default defaultValue: Bool, from defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? defaultValue
    }

    private static func loadInt(_ key: String, default defaultValue: Int, from defaults: UserDefaults) -> Int {
        defaults.object(forKey: key) as? Int ?? defaultValue
    }
    
    /// UDP port for the LocalCast control channel (app list, focus, isolate, stream requests).
    /// Host listens here; client connects here. If your firewall blocks 5904, change this and ensure
    /// both host and client use the same port (e.g. via a build-time constant or settings).
    static let hostPort: UInt16 = 5904

    // MARK: - Clipboard sync

    /// TCP port for the clipboard bulk channel. The host listens here only
    /// while a session with an authenticated, non-loopback client is running;
    /// the client initiates every connection regardless of transfer direction.
    /// 5905 is taken by the TCP network-test control service.
    static let clipboardPort: UInt16 = 5906

    /// Clipboard payloads whose encoded size is at or below this ride the UDP
    /// session inline (triple-send, updateId dedup). Larger payloads and all
    /// files go over the TCP bulk channel, which retransmits; a multi-fragment
    /// UDP control message dies on any single lost fragment.
    static let clipboardInlineLimit = 32 * 1024

    /// Hard ceiling both sessions apply to a received clipboardUpdate packet
    /// before decoding: the inline limit plus JSON/base64 slack. Kept next to
    /// the limit so the two cannot drift apart.
    static let clipboardInlinePacketCap = 64 * 1024

    /// Upper bound for one bulk transfer (1 GiB). Copying something larger is
    /// skipped with a log rather than stalling the session.
    static let clipboardMaxTransferBytes: Int64 = 1024 * 1024 * 1024

    /// Upper bound on files/folders in a single clipboard copy or LocalCast drop.
    static let clipboardMaxFiles = 512

    /// A bulk transfer with no frame activity for this long is abandoned.
    static let clipboardIdleTimeout: TimeInterval = 30
}

// MARK: - Live Streaming Quality Tuning

/// Continuous, live-adjustable streaming parameters.
/// The master `quality` slider (0.0–1.0) smoothly interpolates all derived
/// values between the "low" and "ultra" extremes. Individual overrides let
/// power users fine-tune specific axes.
class StreamingTuning: ObservableObject {
    private enum DefaultsKey {
        static let quality = "localCastLiveQuality"
        static let fps = "localCastLiveFpsOverride"
        static let bitrate = "localCastLiveBitrateOverride"
        static let encoderQuality = "localCastLiveEncoderQualityOverride"
        static let maxDimension = "localCastLiveMaxDimensionOverride"
    }
    
    // MARK: - Master slider (0.0 = lowest, 1.0 = best)
    
    @Published var quality: Double = 1.0 {
        didSet {
            let clamped = quality.clamped(to: 0...1)
            if clamped != quality { quality = clamped }
        }
    }
    
    // MARK: - Individual overrides (nil = derive from master slider)
    
    @Published var fpsOverride: Int?
    @Published var bitrateOverride: Int?          // Mbps
    @Published var encoderQualityOverride: Float?  // 0.0–1.0
    @Published var maxDimensionOverride: Int?
    
    // MARK: - Resolved (effective) values
    
    /// Effective FPS (override or display-harmonic step derived from master slider).
    /// Discrete 30/60/120 Hz steps evenly divide 60 Hz and 120 Hz ProMotion
    /// panels so capture cadence never beats against scanout.
    var effectiveFps: Int {
        if let fps = fpsOverride { return min(max(fps, 15), 120) }
        return Self.harmonicFps(forQuality: quality)
    }

    /// Map master slider quality (0...1) to display-harmonic frame rates.
    static func harmonicFps(forQuality quality: Double) -> Int {
        let clamped = quality.clamped(to: 0...1)
        if clamped < 0.25 { return 30 }
        if clamped < 0.75 { return 60 }
        return 120
    }

    /// Snap a requested FPS to the highest harmonic divisor of `displayRefreshRate`
    /// that does not exceed `requested` (e.g. 120/60/30/15 for 120 Hz, 60/30/15 for 60 Hz).
    static func harmonicFps(requested: Int, displayRefreshRate: Int) -> Int {
        let clampedRequested = min(max(requested, 15), 120)
        let baseHz = min(max(displayRefreshRate, 30), 120)
        var candidates: [Int] = []
        if baseHz >= 120 {
            candidates = [120, 60, 30, 15]
        } else if baseHz >= 60 {
            candidates = [60, 30, 15]
        } else {
            candidates = [baseHz, max(15, baseHz / 2), 15]
        }
        return candidates.first(where: { $0 <= clampedRequested }) ?? candidates.last ?? 15
    }
    
    /// Effective bitrate in Mbps (override or interpolated).
    var effectiveBitrateMbps: Int {
        if let br = bitrateOverride { return min(max(br, 8), 400) }
        return Self.interpolate(low: 8, high: 150, t: quality)
    }
    
    /// Effective encoder quality hint (override or interpolated).
    var effectiveEncoderQuality: Float {
        if let q = encoderQualityOverride { return q.isFinite ? min(max(q, 0.4), 1.0) : 0.8 }
        return Float(Self.interpolateDouble(low: 0.40, high: 0.95, t: quality))
    }
    
    /// Effective max capture dimension (override or interpolated).
    var effectiveMaxDimension: Int {
        if let d = maxDimensionOverride { return min(max(d, 640), 8192) & ~1 }
        return Self.interpolate(low: 1280, high: 3840, t: quality) & ~1
    }
    
    /// Effective safety-net keyframe interval in seconds. Loss recovery uses
    /// on-demand keyframeRequest, so a long GOP avoids periodic IDR pumping.
    var effectiveKeyframeInterval: Double {
        Self.interpolateDouble(low: 15.0, high: 60.0, t: quality)
    }
    
    // MARK: - Preset snap points
    
    static let presetValues: [(name: String, quality: Double)] = [
        ("Low",      0.10),
        ("Balanced", 0.40),
        ("High",     0.65),
        ("Ultra",    0.85),
        ("Extreme",  1.00),
    ]
    
    /// Allowed FPS choices for the stepper/picker.
    static let fpsOptions: [Int] = [15, 24, 30, 48, 60, 90, 120]
    
    /// Allowed bitrate choices (Mbps) for the stepper/picker. 200-400 are for
    /// wired multi-gig links (Fast LAN); Wi-Fi cannot sustain them.
    static let bitrateOptions: [Int] = [8, 15, 30, 50, 75, 100, 150, 200, 300, 400]
    
    /// Allowed max-dimension choices for the picker.
    static let dimensionOptions: [Int] = [1280, 1920, 2560, 3840, 5120]
    
    /// Reset all overrides so everything derives from the master slider.
    func resetOverrides() {
        fpsOverride = nil
        bitrateOverride = nil
        encoderQualityOverride = nil
        maxDimensionOverride = nil
    }
    
    /// Snap the master slider to the nearest named preset.
    func snapToNearestPreset() {
        if let closest = Self.presetValues.min(by: { abs($0.quality - quality) < abs($1.quality - quality) }) {
            quality = closest.quality
        }
    }
    
    /// Populate from a `LocalCastConfiguration` (for initial sync).
    func syncFrom(_ config: LocalCastConfiguration) {
        switch config.qualityPreset {
        case .ultra:    quality = 0.85
        case .high:     quality = 0.65
        case .balanced: quality = 0.40
        case .low:      quality = 0.10
        }
        resetOverrides()
    }
    
    // MARK: - Wire payload for client → host sync
    
    func toPayload() -> QualityUpdatePayload {
        QualityUpdatePayload(
            quality: quality,
            fpsOverride: fpsOverride.map { _ in effectiveFps },
            bitrateOverride: bitrateOverride.map { _ in effectiveBitrateMbps },
            encoderQualityOverride: encoderQualityOverride.map { _ in effectiveEncoderQuality },
            maxDimensionOverride: maxDimensionOverride.map { _ in effectiveMaxDimension }
        )
    }
    
    func apply(_ payload: QualityUpdatePayload) {
        quality = payload.quality
        fpsOverride = payload.fpsOverride
        bitrateOverride = payload.bitrateOverride
        encoderQualityOverride = payload.encoderQualityOverride
        maxDimensionOverride = payload.maxDimensionOverride
    }

    /// Persist the live tuning values so a host restart does not reset the slider back
    /// to the preset. This mirrors game-streaming clients: negotiated session
    /// parameters stay stable until the user changes them.
    func saveToDefaults() {
        let defaults = UserDefaults.standard
        defaults.set(quality, forKey: DefaultsKey.quality)
        setOptional(fpsOverride, forKey: DefaultsKey.fps, defaults: defaults)
        setOptional(bitrateOverride, forKey: DefaultsKey.bitrate, defaults: defaults)
        if let encoderQualityOverride {
            defaults.set(Double(encoderQualityOverride), forKey: DefaultsKey.encoderQuality)
        } else {
            defaults.removeObject(forKey: DefaultsKey.encoderQuality)
        }
        setOptional(maxDimensionOverride, forKey: DefaultsKey.maxDimension, defaults: defaults)
    }

    /// Load live tuning values, if present. Returns true when a saved live tune
    /// was found; false means callers should sync from the quality preset.
    @discardableResult
    func loadFromDefaults() -> Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: DefaultsKey.quality) != nil else { return false }
        quality = defaults.double(forKey: DefaultsKey.quality)
        fpsOverride = optionalInt(DefaultsKey.fps, defaults: defaults)
        bitrateOverride = optionalInt(DefaultsKey.bitrate, defaults: defaults)
        if defaults.object(forKey: DefaultsKey.encoderQuality) != nil {
            encoderQualityOverride = Float(defaults.double(forKey: DefaultsKey.encoderQuality))
        } else {
            encoderQualityOverride = nil
        }
        maxDimensionOverride = optionalInt(DefaultsKey.maxDimension, defaults: defaults)
        return true
    }
    
    // MARK: - Interpolation helpers
    
    private static func interpolate(low: Int, high: Int, t: Double) -> Int {
        Int(Double(low) + Double(high - low) * t)
    }
    
    private static func interpolateDouble(low: Double, high: Double, t: Double) -> Double {
        low + (high - low) * t
    }

    private func setOptional(_ value: Int?, forKey key: String, defaults: UserDefaults) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    private func optionalInt(_ key: String, defaults: UserDefaults) -> Int? {
        defaults.object(forKey: key) == nil ? nil : defaults.integer(forKey: key)
    }
}

struct QualityUpdatePayload: Codable, Sendable {
    let quality: Double
    let fpsOverride: Int?
    let bitrateOverride: Int?
    let encoderQualityOverride: Float?
    let maxDimensionOverride: Int?
}

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        isFinite ? min(max(self, range.lowerBound), range.upperBound) : range.lowerBound
    }
}
