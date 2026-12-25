import AppKit
import ApplicationServices
import Darwin
import Foundation

/// Resolves a Finder drop target once (an open Finder folder or unobstructed
/// Desktop), then copies/clones verified received files or folders into it.
/// Other applications require their own drop protocol and are unsupported.
enum RemoteFileDrop {
    private static let maxDirectoryDepth = 32

    struct Destination: Sendable {
        let directoryURL: URL
        fileprivate let device: dev_t
        fileprivate let inode: ino_t
    }

    /// An immutable accessibility snapshot keeps target selection independent of later focus changes.
    struct TargetSnapshot {
        let isFinder: Bool
        let ancestry: [ElementSnapshot]
        var isUnobstructedDesktop = false
        var desktopURL: URL?
    }

    struct ElementSnapshot {
        let role: String?
        let documentURL: URL?
        let itemURL: URL?
    }

    /// Quartz supplies these windows in front-to-back order.
    struct WindowSnapshot {
        let id: CGWindowID
        let ownerPID: pid_t
        let bounds: CGRect
        let alpha: Double
        var layer: Int = 0
    }

    enum DropError: LocalizedError {
        case accessibilityRequired
        case unsupportedTarget
        case unavailableDestination
        case capturedWindowUnavailable
        case destinationChanged
        case invalidFile
        case deliveryFailed(completed: Int, reason: String)

        var errorDescription: String? {
            switch self {
            case .accessibilityRequired:
                return "Enable Accessibility for TidalDrift on the receiving Mac to drop files."
            case .unsupportedTarget:
                return "Drop files onto an open Finder folder or the Desktop. This target does not support file drops."
            case .unavailableDestination:
                return "The Finder folder at the drop location is unavailable or is not writable."
            case .capturedWindowUnavailable:
                return "Bring the shared Finder window to the front on the receiving Mac, then drop the files again."
            case .destinationChanged:
                return "The destination folder moved or changed while the files were being transferred. Drop them again."
            case .invalidFile:
                return "Only regular files and folders can be dropped. Symbolic links and special files are not supported."
            case .deliveryFailed(let completed, let reason):
                let prefix = completed == 0 ? "No files were saved." : "Saved \(completed) item(s) before the drop stopped."
                return "\(prefix) \(reason)"
            }
        }
    }

    /// Hit-tests top-left screen coordinates, respecting the actual window stacking order.
    @MainActor
    static func resolve(at screenPoint: CGPoint, expectedWindowID: CGWindowID? = nil) throws -> Destination {
        guard AXIsProcessTrusted() else { throw DropError.accessibilityRequired }
        guard screenPoint.x.isFinite, screenPoint.y.isFinite,
              abs(screenPoint.x) <= CGFloat(Float.greatestFiniteMagnitude),
              abs(screenPoint.y) <= CGFloat(Float.greatestFiniteMagnitude) else {
            throw DropError.unsupportedTarget
        }
        // Quartz visibility checks and AX must test the same Float-representable point.
        let hitPoint = CGPoint(x: CGFloat(Float(screenPoint.x)), y: CGFloat(Float(screenPoint.y)))
        let initialWindows = try visibleWindows()
        let scopedWindow = try expectedWindowID.map {
            try validateVisibleWindow(at: hitPoint, expectedWindowID: $0, windows: initialWindows)
        }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 1)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(hitPoint.x), Float(hitPoint.y), &hit) == .success,
              let hit else { throw DropError.unsupportedTarget }
        var pid: pid_t = 0
        guard AXUIElementGetPid(hit, &pid) == .success,
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder" else {
            throw DropError.unsupportedTarget
        }
        // A captured click-through overlay must not resolve a Finder window underneath it.
        if let scopedWindow, scopedWindow.ownerPID != pid { throw DropError.capturedWindowUnavailable }

        var ancestry: [ElementSnapshot] = []
        var current: AXUIElement? = hit
        // Malformed or cyclic accessibility trees must not stall the control channel.
        for _ in 0..<48 {
            guard let element = current else { break }
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, owner == pid else { break }
            let role = attribute(kAXRoleAttribute, of: element) as? String
            ancestry.append(ElementSnapshot(
                role: role,
                documentURL: urlAttribute(attribute(kAXDocumentAttribute, of: element)),
                itemURL: urlAttribute(attribute(kAXURLAttribute, of: element))
            ))
            if role == kAXWindowRole as String { break }
            current = parent(of: element)
        }
        let refreshedWindows = try visibleWindows()
        if let scopedWindow {
            let currentWindow = try validateVisibleWindow(
                at: hitPoint, expectedWindowID: scopedWindow.id, windows: refreshedWindows)
            guard currentWindow.ownerPID == pid, currentWindow.bounds == scopedWindow.bounds else {
                throw DropError.capturedWindowUnavailable
            }
        }
        let unobstructedDesktop = expectedWindowID == nil
            && isDesktopUnobstructed(at: hitPoint, windows: initialWindows)
            && isDesktopUnobstructed(at: hitPoint, windows: refreshedWindows)
        let desktopURL = unobstructedDesktop
            ? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            : nil
        return try resolve(snapshot: TargetSnapshot(
            isFinder: true,
            ancestry: ancestry,
            isUnobstructedDesktop: unobstructedDesktop,
            desktopURL: desktopURL
        ))
    }

    /// Returns true only when no visible normal-or-above Quartz window covers `point`.
    static func isDesktopUnobstructed(at point: CGPoint, windows: [WindowSnapshot]) -> Bool {
        guard point.x.isFinite, point.y.isFinite else { return false }
        for window in windows {
            guard window.alpha.isFinite,
                  window.bounds.origin.x.isFinite, window.bounds.origin.y.isFinite,
                  window.bounds.width.isFinite, window.bounds.height.isFinite else {
                return false
            }
            guard window.alpha > 0, window.layer >= 0, window.bounds.contains(point) else { continue }
            return false
        }
        return true
    }

    /// A desktop-independent stream can show an obscured window. Never deliver into its cover.
    /// Treat every visible intersecting Quartz window as a possible cover, including overlays.
    static func validateVisibleWindow(
        at point: CGPoint, expectedWindowID: CGWindowID, windows: [WindowSnapshot]
    ) throws -> WindowSnapshot {
        guard point.x.isFinite, point.y.isFinite, expectedWindowID != kCGNullWindowID else {
            throw DropError.capturedWindowUnavailable
        }
        for window in windows {
            guard window.alpha.isFinite,
                  window.bounds.origin.x.isFinite, window.bounds.origin.y.isFinite,
                  window.bounds.width.isFinite, window.bounds.height.isFinite else {
                throw DropError.capturedWindowUnavailable
            }
            guard window.alpha > 0, window.bounds.contains(point) else { continue }
            guard window.id == expectedWindowID else { throw DropError.capturedWindowUnavailable }
            return window
        }
        throw DropError.capturedWindowUnavailable
    }

    private static func visibleWindows() throws -> [WindowSnapshot] {
        // Apple's optionOnScreenOnly contract guarantees front-to-back ordering.
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            throw DropError.capturedWindowUnavailable
        }
        return try list.map { window in
            guard let id = window[kCGWindowNumber as String] as? NSNumber,
                  let owner = window[kCGWindowOwnerPID as String] as? NSNumber,
                  let alpha = window[kCGWindowAlpha as String] as? NSNumber,
                  let dictionary = window[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary) else {
                throw DropError.capturedWindowUnavailable
            }
            let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            return WindowSnapshot(
                id: id.uint32Value,
                ownerPID: owner.int32Value,
                bounds: bounds,
                alpha: alpha.doubleValue,
                layer: layer
            )
        }
    }

    /// Selects the closest directory represented by the hit element, its Finder
    /// window, or the unobstructed Finder Desktop scroll area.
    static func resolve(snapshot: TargetSnapshot) throws -> Destination {
        guard snapshot.isFinder else { throw DropError.unsupportedTarget }
        if let windowIndex = snapshot.ancestry.firstIndex(where: { $0.role == kAXWindowRole as String }) {
            for element in snapshot.ancestry[...windowIndex] {
                for candidate in [element.itemURL, element.documentURL].compactMap({ $0 }) {
                    return try pinWritableDirectory(candidate)
                }
            }
            throw DropError.unsupportedTarget
        }

        // Unobstructed Finder Desktop: AX ancestry hits Finder's Desktop scroll
        // area (or an item inside it) with no AXWindow ancestor.
        guard snapshot.isUnobstructedDesktop,
              let scrollIndex = snapshot.ancestry.firstIndex(where: { $0.role == kAXScrollAreaRole as String }) else {
            throw DropError.unsupportedTarget
        }
        for element in snapshot.ancestry[...scrollIndex] {
            for candidate in [element.itemURL, element.documentURL].compactMap({ $0 }) {
                return try pinWritableDirectory(candidate)
            }
        }
        guard let desktopURL = snapshot.desktopURL else { throw DropError.unsupportedTarget }
        return try pinWritableDirectory(desktopURL)
    }

    private static func pinWritableDirectory(_ candidate: URL) throws -> Destination {
        // An explicit URL identifies this target. Falling through from a file,
        // search view, or vanished folder would silently redirect the drop.
        guard candidate.isFileURL else { throw DropError.unsupportedTarget }
        let directory = candidate.standardizedFileURL.resolvingSymlinksInPath()
        guard let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) else {
            throw DropError.unavailableDestination
        }
        // A Finder application/package icon is a distinct drop target, not a folder.
        guard values.isPackage != true else { throw DropError.unsupportedTarget }
        guard values.isDirectory == true else { throw DropError.unsupportedTarget }
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw DropError.unavailableDestination }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              faccessat(descriptor, ".", W_OK, 0) == 0 else { throw DropError.unavailableDestination }
        return Destination(directoryURL: directory, device: info.st_dev, inode: info.st_ino)
    }
}

extension RemoteFileDrop {
    /// Clones/copies staged files (and optionally verified staged folders)
    /// without overwriting existing names. Call off the main actor.
    /// If a later item fails, the error explicitly reports how many earlier items were saved.
    static func deliver(_ stagedFiles: [URL], to destination: Destination, allowDirectories: Bool = false) throws -> [URL] {
        guard !stagedFiles.isEmpty else { throw DropError.invalidFile }
        let descriptor = open(destination.directoryURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw DropError.destinationChanged }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_dev == destination.device, info.st_ino == destination.inode else {
            throw DropError.destinationChanged
        }
        var delivered: [URL] = []
        do {
            for source in stagedFiles {
                try Task.checkCancellation()
                let name = try deliverItem(source, into: descriptor, allowDirectories: allowDirectories)
                delivered.append(destination.directoryURL.appendingPathComponent(name))
                // The descriptor prevents redirection during delivery. Detect a concurrent
                // move too, so success never returns paths into a replacement folder.
                var current = stat()
                guard lstat(destination.directoryURL.path, &current) == 0,
                      current.st_dev == destination.device, current.st_ino == destination.inode else {
                    throw DropError.destinationChanged
                }
            }
        } catch {
            throw DropError.deliveryFailed(completed: delivered.count, reason: error.localizedDescription)
        }
        return delivered
    }

    private static func deliverItem(_ source: URL, into directory: Int32, allowDirectories: Bool) throws -> String {
        let filename = source.lastPathComponent
        guard source.isFileURL, isValidEntryName(filename) else {
            throw DropError.invalidFile
        }
        // O_NONBLOCK prevents an unexpected FIFO from blocking before fstat can reject it.
        let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw DropError.invalidFile }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0 else { throw DropError.invalidFile }
        let kind = info.st_mode & mode_t(S_IFMT)
        if kind == mode_t(S_IFREG) {
            return try deliverRegularFile(fd: input, filename: filename, into: directory)
        }
        if allowDirectories && kind == mode_t(S_IFDIR) {
            return try deliverDirectory(fd: input, name: filename, into: directory)
        }
        throw DropError.invalidFile
    }

    private static func deliverRegularFile(fd input: Int32, filename: String, into directory: Int32) throws -> String {
        let temporaryName = ".localcast-\(UUID().uuidString)"
        var published = false
        defer {
            if !published { unlinkat(directory, temporaryName, 0) }
        }
        try cloneOrCopyRegularFile(inputFD: input, into: directory, named: temporaryName)
        try Task.checkCancellation()
        let name = try publishExclusive(temporaryName: temporaryName, originalName: filename, in: directory)
        published = true
        return name
    }

    /// Prefer O(1) APFS `fclonefileat` on the same volume, falling back to
    /// `fcopyfile` across volumes or non-APFS filesystems.
    private static func cloneOrCopyRegularFile(inputFD: Int32, into directory: Int32, named name: String) throws {
        if fclonefileat(inputFD, directory, name, 0) == 0 {
            return
        }
        let output = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw posixError() }
        defer { close(output) }
        guard fcopyfile(inputFD, output, nil, copyfile_flags_t(COPYFILE_ALL)) == 0 else {
            throw posixError()
        }
    }

    private static func deliverDirectory(fd sourceDirFD: Int32, name: String, into directory: Int32) throws -> String {
        let temporaryName = ".localcast-\(UUID().uuidString)"
        guard mkdirat(directory, temporaryName, 0o700) == 0 else { throw posixError() }
        let tempFD = openat(directory, temporaryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard tempFD >= 0 else {
            unlinkat(directory, temporaryName, AT_REMOVEDIR)
            throw posixError()
        }
        var published = false
        defer {
            if !published {
                removeTemporaryTree(fd: tempFD)
                unlinkat(directory, temporaryName, AT_REMOVEDIR)
            }
            close(tempFD)
        }

        try copyDirectoryContents(from: sourceDirFD, to: tempFD, depth: 1)
        try Task.checkCancellation()
        let finalName = try publishExclusive(temporaryName: temporaryName, originalName: name, in: directory)
        published = true
        return finalName
    }

    private static func copyDirectoryContents(from sourceFD: Int32, to destFD: Int32, depth: Int) throws {
        guard depth <= maxDirectoryDepth else { throw DropError.invalidFile }
        let dupFD = dup(sourceFD)
        guard dupFD >= 0 else { throw posixError() }
        guard let dir = fdopendir(dupFD) else {
            close(dupFD)
            throw posixError()
        }
        defer { closedir(dir) }

        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { throw posixError() }
                return
            }
            let length = Int(entry.pointee.d_namlen)
            let childName = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: length + 1) { String(validatingUTF8: $0) }
            }
            guard let childName else { throw DropError.invalidFile }
            if childName == "." || childName == ".." { continue }
            guard isValidEntryName(childName) else { throw DropError.invalidFile }

            let childFD = openat(sourceFD, childName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard childFD >= 0 else { throw DropError.invalidFile }
            defer { close(childFD) }

            var childStat = stat()
            guard fstat(childFD, &childStat) == 0 else { throw DropError.invalidFile }
            let kind = childStat.st_mode & mode_t(S_IFMT)
            if kind == mode_t(S_IFREG) {
                try cloneOrCopyRegularFile(inputFD: childFD, into: destFD, named: childName)
            } else if kind == mode_t(S_IFDIR) {
                guard mkdirat(destFD, childName, 0o700) == 0 else { throw posixError() }
                let destChildFD = openat(destFD, childName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard destChildFD >= 0 else { throw posixError() }
                defer { close(destChildFD) }
                try copyDirectoryContents(from: childFD, to: destChildFD, depth: depth + 1)
            } else {
                throw DropError.invalidFile
            }
        }
    }

    private static func removeTemporaryTree(fd dirFD: Int32) {
        let dupFD = dup(dirFD)
        guard dupFD >= 0, let dir = fdopendir(dupFD) else {
            if dupFD >= 0 { close(dupFD) }
            return
        }
        defer { closedir(dir) }

        var names: [String] = []
        while let entry = readdir(dir) {
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: length + 1) { String(validatingUTF8: $0) }
            }
            if let name, name != ".", name != ".." { names.append(name) }
        }
        for name in names {
            var info = stat()
            guard fstatat(dirFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            if info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) {
                let child = openat(dirFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if child >= 0 {
                    removeTemporaryTree(fd: child)
                    close(child)
                }
                unlinkat(dirFD, name, AT_REMOVEDIR)
            } else {
                unlinkat(dirFD, name, 0)
            }
        }
    }

    private static func publishExclusive(temporaryName: String, originalName: String, in directory: Int32) throws -> String {
        // Publish only a complete item. RENAME_EXCL closes the check-then-copy overwrite race.
        for suffix in 0..<10_000 {
            let name = uniqueName(originalName, suffix: suffix)
            if renameatx_np(directory, temporaryName, directory, name, UInt32(RENAME_EXCL)) == 0 {
                return name
            }
            guard errno == EEXIST else { throw posixError() }
        }
        throw DropError.deliveryFailed(completed: 0, reason: "Too many items with the same name already exist in this folder.")
    }

    private static func isValidEntryName(_ filename: String) -> Bool {
        !filename.isEmpty && filename != "." && filename != ".."
            && !filename.contains("/") && !filename.contains(":")
            && !filename.contains("\0") && filename.utf8.count <= 255
    }

    private static func uniqueName(_ original: String, suffix: Int) -> String {
        guard suffix > 0 else { return original }
        let path = original as NSString
        let ext = path.pathExtension
        let ending = " (\(suffix))" + (ext.isEmpty ? "" : ".\(ext)")
        var stem = path.deletingPathExtension
        // Preserve Unicode scalar boundaries while staying within APFS's filename byte limit.
        while (stem + ending).utf8.count > 255, !stem.isEmpty { stem.removeLast() }
        return stem + ending
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func parent(of element: AXUIElement) -> AXUIElement? {
        guard let value = attribute(kAXParentAttribute, of: element),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        // Core Foundation's runtime type check above establishes the concrete AX reference type.
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private static func urlAttribute(_ value: CFTypeRef?) -> URL? {
        if let url = value as? URL { return url }
        guard let string = value as? String else { return nil }
        return URL(string: string)
    }
}
