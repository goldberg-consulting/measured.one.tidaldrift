import AppKit
import XCTest
@testable import TidalDrift

/// Unit tests exercise clipboard state transitions even when pasteboard services
/// are unavailable. As in AppKit, clearing takes ownership and changes the count.
/// Writes to that same clipboard item do not invalidate its recorded count.
final class MemoryClipboard: ClipboardBoard {
    private var values: [NSPasteboard.PasteboardType: Data] = [:]
    private(set) var changeCount = 0
    private(set) var clipboardFileURLs: [URL] = []
    var types: [NSPasteboard.PasteboardType]? { Array(values.keys) }

    @discardableResult
    func clearContents() -> Int {
        values.removeAll()
        clipboardFileURLs.removeAll()
        changeCount += 1
        return changeCount
    }

    func data(forType type: NSPasteboard.PasteboardType) -> Data? { values[type] }

    func string(forType type: NSPasteboard.PasteboardType) -> String? {
        values[type].flatMap { String(data: $0, encoding: .utf8) }
    }

    @discardableResult
    func setData(_ data: Data?, forType type: NSPasteboard.PasteboardType) -> Bool {
        values[type] = data
        return true
    }

    @discardableResult
    func setString(_ string: String, forType type: NSPasteboard.PasteboardType) -> Bool {
        setData(Data(string.utf8), forType: type)
    }

    @discardableResult
    func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool {
        guard let urls = objects as? [URL], urls.allSatisfy(\.isFileURL) else {
            XCTFail("MemoryClipboard supports local file URLs only")
            return false
        }
        clipboardFileURLs = urls
        return true
    }
}

/// AppKit integration tests use real private boards. Check the external service
/// separately from the code under test and fail closed on release machines.
func systemTestPasteboard() throws -> NSPasteboard {
    let systemBoard: NSPasteboard? = NSPasteboard.withUniqueName()
    systemBoard?.clearContents()
    let probe = UUID().uuidString
    guard let board = systemBoard, board.setString(probe, forType: .string),
          board.string(forType: .string) == probe else {
        systemBoard?.releaseGlobally()
        let message = "Private NSPasteboard round trip unavailable. Run in a macOS login session with pasteboard access."
        if ProcessInfo.processInfo.environment["LOCALCAST_REQUIRE_HARDWARE_TESTS"] == "1" {
            throw NSError(domain: "TidalDriftTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        throw XCTSkip(message)
    }
    board.clearContents()
    return board
}
