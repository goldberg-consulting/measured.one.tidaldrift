import Foundation

/// Display callbacks can arrive out of order and after a session has ended.
/// Only distinct pictures that actually reached the screen count as progress.
/// Main thread only. Resizing or retrying a drawable reuses the same ticket.
struct MetalPresentation {
    struct Ticket: Equatable {
        fileprivate var generation: UInt64 = 0
        fileprivate var revision: UInt64 = 0
    }

    private(set) var current = Ticket()
    private var displayed: UInt64 = 0

    mutating func pictureChanged() {
        current.revision &+= 1
    }

    mutating func invalidateCallbacks() {
        current.generation &+= 1
    }

    func isPending(_ ticket: Ticket) -> Bool {
        ticket.generation == current.generation && ticket.revision > displayed
    }

    mutating func confirm(_ ticket: Ticket) -> Bool {
        guard isPending(ticket) else { return false }
        displayed = ticket.revision
        return true
    }

    /// Command completion and scan-out are independent Metal callbacks. Both
    /// must succeed, in either order, before the viewer can report a picture.
    final class Receipt {
        enum Event {
            case completed
            case presented(at: TimeInterval)
        }

        private var completed = false
        private var presented = false

        func record(_ event: Event) -> Bool {
            switch event {
            case .completed: completed = true
            case .presented(let time): presented = time.isFinite && time > 0
            }
            return completed && presented
        }
    }
}

/// Drained by the display link under the same lock as the full-frame queue.
/// A full picture supersedes every previous tile. Bound both bytes and work
/// when the display is occluded or the main thread cannot keep up.
struct PendingCanvasTiles {
    private(set) var tiles: [TileCodec.Tile] = []
    private(set) var needsFullPicture = false
    private var bytes = 0

    mutating func append(_ tile: TileCodec.Tile) {
        guard !needsFullPicture else { return }
        guard tiles.count < 64, tile.bgra.count <= 32 * 1024 * 1024 - bytes else {
            tiles.removeAll()
            bytes = 0
            needsFullPicture = true
            return
        }
        tiles.append(tile)
        bytes += tile.bgra.count
    }
}
