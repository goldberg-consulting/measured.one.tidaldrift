import Foundation

/// Parsed semantic version supporting optional leading `v`, arbitrary numeric
/// segments, pre-release identifiers, and ignored build metadata.
struct SemanticVersion: Equatable, Comparable, Sendable {
    enum PrereleaseIdentifier: Equatable, Comparable, Sendable {
        case numeric(Int)
        case text(String)

        static func < (lhs: PrereleaseIdentifier, rhs: PrereleaseIdentifier) -> Bool {
            switch (lhs, rhs) {
            case let (.numeric(left), .numeric(right)):
                return left < right
            case let (.text(left), .text(right)):
                return left < right
            case (.numeric, .text):
                return true
            case (.text, .numeric):
                return false
            }
        }
    }

    let rawValue: String
    let components: [Int]
    let prerelease: [PrereleaseIdentifier]

    init?(_ raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.first == "v" || trimmed.first == "V" {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        // Strip SemVer build metadata (+...)
        let withoutBuild = trimmed.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
        guard !withoutBuild.isEmpty else { return nil }

        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreSegments = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard coreSegments.count >= 2 else { return nil }

        var parsedCore: [Int] = []
        parsedCore.reserveCapacity(coreSegments.count)
        for segment in coreSegments {
            guard !segment.isEmpty, segment.allSatisfy(\.isASCII), let value = Int(segment), value >= 0 else {
                return nil
            }
            parsedCore.append(value)
        }

        var parsedPrerelease: [PrereleaseIdentifier] = []
        if parts.count == 2 {
            let preSegments = parts[1].split(separator: ".", omittingEmptySubsequences: false)
            guard !preSegments.isEmpty else { return nil }
            for segment in preSegments {
                guard !segment.isEmpty,
                      segment.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
                    return nil
                }
                if segment.allSatisfy(\.isNumber), let number = Int(segment) {
                    parsedPrerelease.append(.numeric(number))
                } else {
                    parsedPrerelease.append(.text(String(segment)))
                }
            }
        }

        self.rawValue = withoutBuild
        self.components = parsedCore
        self.prerelease = parsedPrerelease
    }

    private var normalizedComponents: [Int] {
        var result = components
        while result.count > 2, result.last == 0 {
            result.removeLast()
        }
        return result
    }

    static func == (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        lhs.normalizedComponents == rhs.normalizedComponents && lhs.prerelease == rhs.prerelease
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        let maxCount = max(lhs.components.count, rhs.components.count)
        for idx in 0..<maxCount {
            let left = idx < lhs.components.count ? lhs.components[idx] : 0
            let right = idx < rhs.components.count ? rhs.components[idx] : 0
            if left != right {
                return left < right
            }
        }

        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty {
            return false
        }
        if lhs.prerelease.isEmpty {
            return false
        }
        if rhs.prerelease.isEmpty {
            return true
        }

        let minPreCount = min(lhs.prerelease.count, rhs.prerelease.count)
        for idx in 0..<minPreCount where lhs.prerelease[idx] != rhs.prerelease[idx] {
            return lhs.prerelease[idx] < rhs.prerelease[idx]
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

enum UpdateCheckResult: Equatable, Sendable {
    case upToDate(currentVersion: String, latestVersion: String, releaseURL: URL)
    case updateAvailable(currentVersion: String, latestVersion: String, releaseURL: URL)
    case failed(message: String, releasesURL: URL)
}

/// User-initiated GitHub release checker. Performs no background polling,
/// downloads, or automatic installs.
@MainActor
final class UpdateCheckService: ObservableObject {
    typealias DataFetcher = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private struct GitHubReleaseResponse: Decodable {
        let tagName: String

        private enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
        }
    }

    static let shared = UpdateCheckService()

    nonisolated static let latestReleaseAPIURL = URL(
        string: "https://api.github.com/repos/goldberg-consulting/measured.one.tidaldrift/releases/latest"
    )!
    nonisolated static let defaultReleasesURL = URL(
        string: "https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/latest"
    )!
    nonisolated static let homebrewUpgradeCommand = "brew update && brew upgrade --cask tidaldrift"

    @Published private(set) var isChecking = false
    @Published private(set) var lastResult: UpdateCheckResult?

    private let fetchData: DataFetcher
    private let currentVersionProvider: () -> String

    init(
        fetchData: @escaping DataFetcher = { request in
            try await URLSession.shared.data(for: request)
        },
        currentVersionProvider: @escaping () -> String = { Bundle.main.appVersion }
    ) {
        self.fetchData = fetchData
        self.currentVersionProvider = currentVersionProvider
    }

    /// Queries the GitHub latest release endpoint once and updates `lastResult`.
    @discardableResult
    func checkForUpdates() async -> UpdateCheckResult {
        if isChecking, let existing = lastResult {
            return existing
        }
        isChecking = true
        defer { isChecking = false }

        let currentVersionString = currentVersionProvider()
        let request = Self.makeLatestReleaseRequest(currentVersion: currentVersionString)

        do {
            let (data, response) = try await fetchData(request)
            let result = Self.evaluate(
                data: data,
                response: response,
                currentVersionString: currentVersionString
            )
            lastResult = result
            return result
        } catch {
            let result = UpdateCheckResult.failed(
                message: "Could not reach GitHub to check for updates. Check your internet connection or open the releases page.",
                releasesURL: Self.defaultReleasesURL
            )
            lastResult = result
            return result
        }
    }

    static func makeLatestReleaseRequest(currentVersion: String) -> URLRequest {
        var request = URLRequest(url: latestReleaseAPIURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("TidalDrift/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        return request
    }

    nonisolated static func releaseURL(for version: SemanticVersion, rawTagName: String? = nil) -> URL {
        let prefix: String
        if let rawTagName {
            let trimmed = rawTagName.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("V") {
                prefix = "V"
            } else if trimmed.hasPrefix("v") {
                prefix = "v"
            } else {
                prefix = ""
            }
        } else {
            prefix = "v"
        }

        let tag = "\(prefix)\(version.rawValue)"
        guard !tag.isEmpty,
              tag != ".",
              tag != "..",
              !tag.contains(".."),
              tag.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else {
            return defaultReleasesURL
        }

        var components = URLComponents()
        components.scheme = "https"
        components.host = "github.com"
        components.path = "/goldberg-consulting/measured.one.tidaldrift/releases/tag/\(tag)"
        return components.url ?? defaultReleasesURL
    }

    nonisolated static func evaluate(
        data: Data,
        response: URLResponse,
        currentVersionString: String
    ) -> UpdateCheckResult {
        if let httpResponse = response as? HTTPURLResponse {
            if httpResponse.statusCode == 403 || httpResponse.statusCode == 429 {
                return .failed(
                    message: "GitHub API rate limit reached. Open the releases page directly to check.",
                    releasesURL: defaultReleasesURL
                )
            }
            guard (200...299).contains(httpResponse.statusCode) else {
                return .failed(
                    message: "GitHub returned HTTP \(httpResponse.statusCode). Try again later or open the releases page.",
                    releasesURL: defaultReleasesURL
                )
            }
        }

        guard let payload = try? JSONDecoder().decode(GitHubReleaseResponse.self, from: data) else {
            return .failed(
                message: "Could not read release information from GitHub.",
                releasesURL: defaultReleasesURL
            )
        }

        guard let latest = SemanticVersion(payload.tagName),
              let current = SemanticVersion(currentVersionString) else {
            return .failed(
                message: "Could not compare version \(currentVersionString) with release \(payload.tagName).",
                releasesURL: defaultReleasesURL
            )
        }

        let releaseURL = releaseURL(for: latest, rawTagName: payload.tagName)
        if latest > current {
            return .updateAvailable(
                currentVersion: current.rawValue,
                latestVersion: latest.rawValue,
                releaseURL: releaseURL
            )
        }
        return .upToDate(
            currentVersion: current.rawValue,
            latestVersion: latest.rawValue,
            releaseURL: releaseURL
        )
    }
}
