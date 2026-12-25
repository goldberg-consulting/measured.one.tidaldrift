import Darwin
import Foundation

/// Cleanup utilities for LocalCast clipboard/drop staging directories under
/// `<temporaryDirectory>/TidalDriftClipboard/<UUID>/`.
enum ClipboardStagingCleanup {
    static let rootDirectoryName = "TidalDriftClipboard"

    static var defaultRoot: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(rootDirectoryName, isDirectory: true)
    }

    /// Remove the per-transfer UUID staging directory containing `urls`,
    /// refusing to touch anything whose parent is not `TidalDriftClipboard`.
    static func removeStagingDirectory(for urls: [URL], rootName: String = rootDirectoryName) {
        guard let first = urls.first else { return }
        removeStagingDirectory(first.deletingLastPathComponent(), rootName: rootName)
    }

    static func removeStagingDirectory(_ directory: URL, rootName: String = rootDirectoryName) {
        let standardized = directory.standardizedFileURL
        guard standardized.deletingLastPathComponent().lastPathComponent == rootName else { return }
        try? FileManager.default.removeItem(at: standardized)
    }

    /// Sweep leftover staging directories from earlier crashes or force-quits.
    /// When `olderThan` is nil (startup), all child directories are removed.
    @discardableResult
    static func sweepStaleDirectories(in root: URL = defaultRoot, olderThan maxAge: TimeInterval? = nil) -> Int {
        let manager = FileManager.default
        guard let children = try? manager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: []
        ) else { return 0 }

        let cutoff = maxAge.map { Date().addingTimeInterval(-$0) }
        var removed = 0
        for child in children {
            if let cutoff,
               let values = try? child.resourceValues(forKeys: [.contentModificationDateKey]),
               let modified = values.contentModificationDate,
               modified > cutoff {
                continue
            }
            do {
                try manager.removeItem(at: child)
                removed += 1
            } catch {
                continue
            }
        }
        return removed
    }
}

/// One scanned item (file or directory) in a targeted LocalCast file drop.
struct ClipboardDropEntry: Sendable {
    let url: URL
    let stub: ClipboardFileStub
}

/// Scans dropped files and folders without following symlinks, enforcing LAN
/// size, entry count, depth, and filename safety bounds.
enum ClipboardDropScanner {
    static let maxDepth = 32

    static func sanitizeRelativePath(_ raw: String) -> [String]? {
        guard !raw.isEmpty, !raw.utf8.contains(0), !raw.contains("\\"), !raw.contains(":") else {
            return nil
        }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.count <= maxDepth else { return nil }
        guard ClipboardBulkFraming.sanitizeFileName(parts[0]) != nil else { return nil }
        for part in parts {
            guard !part.isEmpty, part != ".", part != "..", part.utf8.count <= 255 else {
                return nil
            }
        }
        return parts
    }

    static func scan(_ urls: [URL], allowDirectories: Bool) -> [ClipboardDropEntry]? {
        guard !urls.isEmpty else { return nil }
        var builder = Builder(allowDirectories: allowDirectories)
        for url in urls {
            guard url.isFileURL else { return nil }
            let name = url.lastPathComponent
            guard ClipboardBulkFraming.sanitizeFileName(name) != nil else { return nil }
            guard let parent = realpath(url.deletingLastPathComponent().path, nil) else { return nil }
            defer { free(parent) }
            guard let prefix = String(validatingUTF8: parent) else { return nil }
            let canonicalPath = prefix == "/" ? prefix + name : prefix + "/" + name
            guard builder.visit(
                path: canonicalPath,
                relativePath: name,
                name: name,
                depth: 1,
                relativeTo: AT_FDCWD
            ) else {
                return nil
            }
        }
        return builder.entries.isEmpty ? nil : builder.entries
    }

    private struct Builder {
        let allowDirectories: Bool
        var entries: [ClipboardDropEntry] = []
        var totalBytes: Int64 = 0
        var seenCanonicalPaths: Set<String> = []

        mutating func visit(
            path: String,
            relativePath: String,
            name: String,
            depth: Int,
            relativeTo parentFD: Int32
        ) -> Bool {
            guard depth <= maxDepth,
                  entries.count < LocalCastConfiguration.clipboardMaxFiles,
                  ClipboardDropScanner.sanitizeRelativePath(relativePath) != nil else {
                return false
            }

            let canonical = relativePath
                .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                .precomposedStringWithCanonicalMapping
            guard seenCanonicalPaths.insert(canonical).inserted else { return false }

            var original = stat()
            let target = parentFD == AT_FDCWD ? path : name
            guard fstatat(parentFD, target, &original, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
            let kind = original.st_mode & S_IFMT
            guard kind == S_IFREG || (allowDirectories && kind == S_IFDIR) else { return false }

            let fd = openat(parentFD, target, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { close(fd) }

            var info = stat()
            guard fstat(fd, &info) == 0,
                  info.st_dev == original.st_dev,
                  info.st_ino == original.st_ino,
                  info.st_mode & S_IFMT == kind else { return false }

            let isDir = kind == S_IFDIR
            let size: Int64 = isDir ? 0 : info.st_size
            guard size >= 0, size <= LocalCastConfiguration.clipboardMaxTransferBytes - totalBytes else {
                return false
            }

            let stub = ClipboardFileStub(
                name: name,
                size: size,
                relativePath: relativePath,
                isDirectory: isDir ? true : nil
            )
            entries.append(ClipboardDropEntry(url: URL(fileURLWithPath: path, isDirectory: isDir), stub: stub))
            totalBytes += size

            guard isDir else { return true }
            return visitChildren(of: fd, path: path, relativePath: relativePath, depth: depth)
        }

        private mutating func visitChildren(of fd: Int32, path: String, relativePath: String, depth: Int) -> Bool {
            let dupFD = dup(fd)
            guard dupFD >= 0 else { return false }
            guard let dir = fdopendir(dupFD) else {
                close(dupFD)
                return false
            }
            defer { closedir(dir) }

            var children: [String] = []
            while true {
                errno = 0
                guard let entry = readdir(dir) else {
                    if errno != 0 { return false }
                    break
                }
                let len = Int(entry.pointee.d_namlen)
                let childName = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: len + 1) { String(validatingUTF8: $0) }
                }
                guard let childName else { return false }
                if childName != ".", childName != ".." {
                    children.append(childName)
                }
            }
            children.sort()
            for child in children {
                guard visit(
                    path: path + "/" + child,
                    relativePath: relativePath + "/" + child,
                    name: child,
                    depth: depth + 1,
                    relativeTo: fd
                ) else {
                    return false
                }
            }
            return true
        }
    }
}
