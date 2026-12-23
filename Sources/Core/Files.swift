import Darwin
import Foundation

public struct RehearseError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }

    static func posix(_ action: String) -> RehearseError {
        RehearseError("\(action): \(String(cString: strerror(errno)))")
    }
}

public enum Kind: String, Codable, Sendable { case file, directory, symlink }

/// What the file system says about one item. Never follows symlinks.
public struct Stamp: Codable, Equatable, Sendable {
    public var kind: Kind
    public var size: Int64
    public var mode: UInt16
    public var modified: Int64
    /// Changes on every write, rename or chmod, and a program can't set it back.
    public var changed: Int64
    public var inode: UInt64

    init?(_ info: stat) {
        switch info.st_mode & S_IFMT {
        case S_IFREG: kind = .file
        case S_IFDIR: kind = .directory
        case S_IFLNK: kind = .symlink
        default: return nil
        }
        size = info.st_size
        mode = info.st_mode & 0o7777
        modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        changed = Int64(info.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(info.st_ctimespec.tv_nsec)
        inode = info.st_ino
    }

    /// Whether someone edited or replaced the item. Ignores the change time, which
    /// macOS also bumps for harmless things such as Finder tags.
    func isSameVersion(as other: Stamp) -> Bool {
        guard kind == other.kind else { return false }
        if kind == .directory { return true }
        return size == other.size && modified == other.modified && inode == other.inode && mode == other.mode
    }
}

public typealias Tree = [String: Stamp]

enum Files {
    static func stamp(_ path: String) -> Stamp? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Stamp(info)
    }

    /// True for anything at all, including sockets and pipes that `stamp` ignores.
    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// Like `stamp`, but nil when a folder on the way is really a link, so that checking
    /// "b/x" can never end up looking at a file somewhere else.
    static func stamp(_ path: String, inside root: String) -> Stamp? {
        for parent in ancestors(of: path) where stamp(root + "/" + parent)?.kind != .directory { return nil }
        return stamp(root + "/" + path)
    }

    static func exists(_ path: String, inside root: String) -> Bool {
        for parent in ancestors(of: path) where stamp(root + "/" + parent)?.kind != .directory { return false }
        return exists(root + "/" + path)
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func linkTarget(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = readlink(path, &buffer, Int(PATH_MAX))
        guard length >= 0 else { return nil }
        buffer[length] = 0
        return String(cString: buffer)
    }

    /// Visits everything below `root`, parents before children. Returns what it couldn't read.
    @discardableResult
    static func walk(_ root: String, _ visit: (String, Stamp) throws -> Void) throws -> [String] {
        guard let start = strdup(root) else { throw RehearseError.posix("Couldn't read \(root)") }
        defer { free(start) }
        var paths: [UnsafeMutablePointer<CChar>?] = [start, nil]
        guard let stream = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
            throw RehearseError.posix("Couldn't read \(root)")
        }
        defer { fts_close(stream) }
        let prefix = strlen(start) + 1
        var skipped: [String] = []
        while let entry = fts_read(stream) {
            let info = Int32(entry.pointee.fts_info)
            if entry.pointee.fts_level == 0 {
                if info == FTS_DNR || info == FTS_ERR || info == FTS_NS {
                    errno = entry.pointee.fts_errno
                    throw RehearseError.posix("Couldn't read \(root)")
                }
                continue
            }
            if info == FTS_DP { continue }
            let relative = String(cString: entry.pointee.fts_path + prefix)
            guard info != FTS_DNR, info != FTS_ERR, info != FTS_NS,
                  let stamp = Stamp(entry.pointee.fts_statp.pointee) else {
                skipped.append(relative)
                continue
            }
            try visit(relative, stamp)
        }
        return skipped
    }

    static func scan(_ root: String) throws -> Tree {
        var tree = Tree()
        try walk(root) { tree[$0] = $1 }
        return tree
    }

    struct Copy {
        var original = Tree()
        var copy = Tree()
        var skipped: [String] = []
    }

    /// Copies a folder. On APFS the copies share storage with the originals until
    /// one side changes, so this is quick and takes almost no space.
    static func copyTree(from source: String, to target: String, scanCopy: Bool = true) throws -> Copy {
        guard mkdir(target, 0o700) == 0 else { throw RehearseError.posix("Couldn't create \(target)") }
        var result = Copy()
        var directories: [String] = [], items: [(path: String, stamp: Stamp)] = []
        var failed = Set<String>()
        result.skipped = try walk(source) { path, stamp in
            if stamp.kind == .directory {
                guard mkdir(target + "/" + path, 0o700) == 0 else { failed.insert(path); return }
                directories.append(path)
                result.original[path] = stamp
            } else {
                items.append((path, stamp))
            }
        }
        // Copying is mostly waiting on the disk, so a few at a time is quicker.
        let lock = NSLock(), batch = 256
        DispatchQueue.concurrentPerform(iterations: (items.count + batch - 1) / batch) { number in
            for item in items[number * batch..<min(items.count, (number + 1) * batch)]
            where !copyItem(from: source + "/" + item.path, to: target + "/" + item.path) {
                lock.lock()
                failed.insert(item.path)
                lock.unlock()
            }
        }
        for item in items where !failed.contains(item.path) { result.original[item.path] = item.stamp }
        result.skipped += failed.sorted()
        // Permissions go on last: a read-only folder couldn't have been filled.
        for path in directories.reversed() {
            copyfile(source + "/" + path, target + "/" + path, nil,
                     copyfile_flags_t(COPYFILE_STAT | COPYFILE_XATTR | COPYFILE_NOFOLLOW))
        }
        if scanCopy { result.copy = try scan(target) }
        return result
    }

    /// Copies one file or symlink, sharing storage when the disk allows it.
    static func copyItem(from source: String, to target: String) -> Bool {
        if clonefile(source, target, UInt32(CLONE_NOFOLLOW)) == 0 { return true }
        return copyfile(source, target, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_NOFOLLOW)) == 0
    }

    static func moveItem(from source: String, to target: String) throws {
        if rename(source, target) == 0 { return }
        guard errno == EXDEV else { throw RehearseError.posix("Couldn't move \(source)") }
        guard copyItem(from: source, to: target) else { throw RehearseError.posix("Couldn't copy \(source)") }
        guard unlink(source) == 0 else { throw RehearseError.posix("Couldn't remove \(source)") }
    }

    static func makeParents(of path: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    }

    static func sameContent(_ a: String, _ b: String) -> Bool {
        let first = open(a, O_RDONLY | O_NOFOLLOW), second = open(b, O_RDONLY | O_NOFOLLOW)
        defer {
            if first >= 0 { close(first) }
            if second >= 0 { close(second) }
        }
        guard first >= 0, second >= 0 else { return false }
        let size = 1 << 18
        var left = [UInt8](repeating: 0, count: size), right = left
        while true {
            let countLeft = read(first, &left, size), countRight = read(second, &right, size)
            guard countLeft >= 0, countLeft == countRight else { return false }
            if countLeft == 0 { return true }
            if memcmp(left, right, countLeft) != 0 { return false }
        }
    }

    /// Whether a path is strictly inside Rehearse's own storage. Anything unusual counts as no.
    static func isOwnFolder(_ path: String, inside home: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        return home.hasPrefix("/") && home.split(separator: "/").count >= 2 && path.hasPrefix(home + "/")
            && !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    /// Deletes a folder that Rehearse itself made, even if a command locked parts of it.
    static func removeOwnFolder(_ path: String, inside home: String) throws {
        guard isOwnFolder(path, inside: home) else {
            throw RehearseError("Refused to delete \(path): it isn't one of Rehearse's own folders.")
        }
        guard exists(path) else { return }
        if (try? FileManager.default.removeItem(atPath: path)) != nil { return }
        lchflags(path, 0)
        chmod(path, 0o700)
        try walk(path) { relative, stamp in
            let item = path + "/" + relative
            lchflags(item, 0)
            if stamp.kind == .directory { chmod(item, 0o700) }
        }
        try FileManager.default.removeItem(atPath: path)
    }
}

/// Every folder above `path`, nearest first: "a/b/c" gives "a/b", "a".
func ancestors(of path: String) -> [String] {
    var result: [String] = []
    var rest = Substring(path)
    while let slash = rest.lastIndex(of: "/") {
        rest = rest[..<slash]
        result.append(String(rest))
    }
    return result
}
