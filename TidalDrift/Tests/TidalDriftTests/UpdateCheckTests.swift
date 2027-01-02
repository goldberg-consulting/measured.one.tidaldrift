import Foundation
import XCTest
@testable import TidalDrift

final class UpdateCheckTests: XCTestCase {
    func test_semanticVersion_parsesAndComparesCorrectly() {
        XCTAssertEqual(SemanticVersion("v1.12.6"), SemanticVersion("1.12.6"))
        XCTAssertEqual(SemanticVersion("1.12"), SemanticVersion("1.12.0"))
        XCTAssertEqual(SemanticVersion("1.12.6+build.42"), SemanticVersion("1.12.6"))

        XCTAssertLessThan(SemanticVersion("1.12.6")!, SemanticVersion("1.12.10")!)
        XCTAssertLessThan(SemanticVersion("1.12.9")!, SemanticVersion("1.13.0")!)
        XCTAssertLessThan(SemanticVersion("1.13.0-beta.1")!, SemanticVersion("1.13.0-rc.1")!)
        XCTAssertLessThan(SemanticVersion("1.13.0-rc.1")!, SemanticVersion("1.13.0")!)

        XCTAssertNil(SemanticVersion(""))
        XCTAssertNil(SemanticVersion("v"))
        XCTAssertNil(SemanticVersion("1"))
        XCTAssertNil(SemanticVersion("1.2.abc"))
        XCTAssertNil(SemanticVersion("1..2"))
    }

    func test_validatedReleaseURL_allowsOnlyTidalDriftGitHubReleases() {
        let valid = "https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/tag/v1.13.0"
        XCTAssertEqual(UpdateCheckService.validatedReleaseURL(from: valid).absoluteString, valid)

        for unsafe in [
            nil,
            "",
            "http://github.com/goldberg-consulting/measured.one.tidaldrift/releases/tag/v1.13.0",
            "https://evil.example.com/goldberg-consulting/measured.one.tidaldrift/releases/tag/v1.13.0",
            "https://github.com/other/repo/releases/tag/v1.13.0",
            "javascript:alert(1)"
        ] {
            XCTAssertEqual(
                UpdateCheckService.validatedReleaseURL(from: unsafe),
                UpdateCheckService.defaultReleasesURL
            )
        }
    }

    @MainActor
    func test_checkForUpdates_queriesOnlyOnExplicitCallAndDetectsNewerRelease() async {
        final class RequestRecorder: @unchecked Sendable {
            var count = 0
            var lastRequest: URLRequest?
        }

        let recorder = RequestRecorder()
        let releaseJSON = Data(
            #"{"tag_name":"v1.13.0","html_url":"https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/tag/v1.13.0"}"#.utf8
        )
        let response = HTTPURLResponse(
            url: UpdateCheckService.latestReleaseAPIURL,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )!

        let service = UpdateCheckService(
            fetchData: { request in
                recorder.count += 1
                recorder.lastRequest = request
                return (releaseJSON, response)
            },
            currentVersionProvider: { "1.12.6" }
        )

        // No background polling at init time.
        XCTAssertEqual(recorder.count, 0)
        XCTAssertNil(service.lastResult)

        let result = await service.checkForUpdates()
        XCTAssertEqual(recorder.count, 1)
        XCTAssertEqual(recorder.lastRequest?.url, UpdateCheckService.latestReleaseAPIURL)
        XCTAssertEqual(recorder.lastRequest?.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
        XCTAssertEqual(
            result,
            .updateAvailable(
                currentVersion: "1.12.6",
                latestVersion: "1.13.0",
                releaseURL: URL(string: "https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/tag/v1.13.0")!
            )
        )
        XCTAssertEqual(service.lastResult, result)
        XCTAssertEqual(UpdateCheckService.homebrewUpgradeCommand, "brew update && brew upgrade --cask tidaldrift")
    }

    @MainActor
    func test_checkForUpdates_reportsUpToDateWhenCurrentMatchesOrExceedsLatest() async {
        let releaseJSON = Data(
            #"{"tag_name":"v1.12.6","html_url":"https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/tag/v1.12.6"}"#.utf8
        )
        let response = HTTPURLResponse(
            url: UpdateCheckService.latestReleaseAPIURL,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )!

        let equalService = UpdateCheckService(
            fetchData: { _ in (releaseJSON, response) },
            currentVersionProvider: { "1.12.6" }
        )
        let equalResult = await equalService.checkForUpdates()
        XCTAssertEqual(
            equalResult,
            .upToDate(
                currentVersion: "1.12.6",
                latestVersion: "1.12.6",
                releaseURL: URL(string: "https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/tag/v1.12.6")!
            )
        )

        let newerLocalService = UpdateCheckService(
            fetchData: { _ in (releaseJSON, response) },
            currentVersionProvider: { "1.12.7" }
        )
        let newerResult = await newerLocalService.checkForUpdates()
        XCTAssertEqual(
            newerResult,
            .upToDate(
                currentVersion: "1.12.7",
                latestVersion: "1.12.6",
                releaseURL: URL(string: "https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/tag/v1.12.6")!
            )
        )
    }

    @MainActor
    func test_checkForUpdates_handlesRateLimitHttpAndNetworkFailures() async {
        let rateLimitResponse = HTTPURLResponse(
            url: UpdateCheckService.latestReleaseAPIURL,
            statusCode: 403,
            httpVersion: nil,
            headerFields: nil
        )!
        let rateLimited = UpdateCheckService(
            fetchData: { _ in (Data(), rateLimitResponse) },
            currentVersionProvider: { "1.12.6" }
        )
        if case let .failed(message, url) = await rateLimited.checkForUpdates() {
            XCTAssertTrue(message.contains("rate limit"))
            XCTAssertEqual(url, UpdateCheckService.defaultReleasesURL)
        } else {
            XCTFail("Expected rate limit failure")
        }

        let networkFailure = UpdateCheckService(
            fetchData: { _ in throw URLError(.notConnectedToInternet) },
            currentVersionProvider: { "1.12.6" }
        )
        if case let .failed(message, url) = await networkFailure.checkForUpdates() {
            XCTAssertTrue(message.contains("GitHub"))
            XCTAssertEqual(url, UpdateCheckService.defaultReleasesURL)
        } else {
            XCTFail("Expected network failure")
        }
    }
}
