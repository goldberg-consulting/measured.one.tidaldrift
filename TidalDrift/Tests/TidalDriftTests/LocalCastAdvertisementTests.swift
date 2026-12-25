import XCTest
@testable import TidalDrift

@MainActor
final class LocalCastAdvertisementTests: XCTestCase {
    func testAdvertisedServiceNamePrefersCustomDisplayNameAndSanitizesApostrophes() {
        XCTAssertEqual(
            LocalCastService.advertisedServiceName(customDisplayName: "Eli\u{2019}s Studio Mac", fallbackName: "Fallback-Mac"),
            "Elis-Studio-Mac"
        )
        XCTAssertEqual(
            LocalCastService.advertisedServiceName(customDisplayName: "Eli's Studio Mac", fallbackName: "Fallback-Mac"),
            "Elis-Studio-Mac"
        )
        XCTAssertEqual(
            LocalCastService.advertisedServiceName(customDisplayName: "   ", fallbackName: "Fallback-Mac"),
            "Fallback-Mac"
        )
        XCTAssertEqual(NetworkUtils.sanitizeServiceName("Eli\u{2019}s MacBook Pro"), "Elis-MacBook-Pro")
        XCTAssertEqual(
            BonjourParsing.normalizedServiceName("Eli\u{2019}s-MacBook-Pro"),
            BonjourParsing.normalizedServiceName("Eli's MacBook Pro")
        )
    }

    func testAdvertisementArgumentsIncludeCustomNameAndPeerMetadata() {
        let args = LocalCastService.advertisementArguments(for: .init(
            displayName: "Studio-Mac",
            port: 5904,
            appVersion: "1.11.4",
            codec: .hevc,
            fps: 60,
            ip: "192.168.1.16",
            authEnabled: true,
            peerId: "peer-1234",
            customDisplayName: "Studio Mac"
        ))
        XCTAssertEqual(Array(args.prefix(5)), ["-R", "Studio-Mac", "_tidaldrift-cast._udp", "local.", "5904"])
        XCTAssertTrue(args.contains("version=1.11.4"))
        XCTAssertTrue(args.contains("codec=hevc"))
        XCTAssertTrue(args.contains("fps=60"))
        XCTAssertTrue(args.contains("ip=192.168.1.16"))
        XCTAssertTrue(args.contains("auth=1"))
        XCTAssertTrue(args.contains("peerId=peer-1234"))
        XCTAssertTrue(args.contains("tdname=Studio Mac"))

        let defaultArgs = LocalCastService.advertisementArguments(for: .init(
            displayName: "Elis-MacBook-Pro",
            port: 5904,
            appVersion: "1.11.4",
            codec: .h264,
            fps: 30,
            ip: "192.168.1.16",
            authEnabled: false,
            peerId: nil,
            customDisplayName: "   "
        ))
        XCTAssertTrue(defaultArgs.contains("codec=h264"))
        XCTAssertTrue(defaultArgs.contains("auth=0"))
        XCTAssertFalse(defaultArgs.contains { $0.hasPrefix("tdname=") })
        XCTAssertFalse(defaultArgs.contains { $0.hasPrefix("peerId=") })
    }

    func testRegistrationOutputParsing() {
        let confirmed = "10:55:48.069  Got a reply for service Studio._tidaldrift-cast._udp.local.: Name now registered and active"
        XCTAssertTrue(LocalCastService.advertisementLineConfirmsRegistration(confirmed))
        XCTAssertFalse(LocalCastService.advertisementLineIndicatesFailure(confirmed))

        let pending = "Registering Service Studio._tidaldrift-cast._udp.local. port 5904"
        XCTAssertFalse(LocalCastService.advertisementLineConfirmsRegistration(pending))
        XCTAssertFalse(LocalCastService.advertisementLineIndicatesFailure(pending))

        let failed = "DNSServiceRegister failed -65537"
        XCTAssertFalse(LocalCastService.advertisementLineConfirmsRegistration(failed))
        XCTAssertTrue(LocalCastService.advertisementLineIndicatesFailure(failed))
    }
}
