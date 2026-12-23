import Darwin
import Foundation

/// One reversible step of copying a result into the real folder.
enum Step: Codable, Equatable {
    /// Deleted by the command: move it into the backup.
    case remove(String)
    /// About to be replaced: put it in the backup too.
    case backUp(String)
    case removeFolder(String, mode: UInt16)
    case makeFolder(String)
    case place(String, replaces: Bool)
    case setMode(String, old: UInt16, new: UInt16)
    /// Permissions of a folder made earlier. Last, because a read-only folder can't be filled.
    case finishFolder(String, mode: UInt16)
}

/// Replaces the rehearsal path with the real one, for files that recorded where they were made.
struct PathRewrite {
    var from: String
    var to: String
    static let sizeLimit: Int64 = 8 << 20

    /// True for programs and other binary files that mention the rehearsal folder.
    func isStuck(in file: String) -> Bool {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file), options: .mappedIfSafe),
              !Self.isText(data) || data.count > Self.sizeLimit else { return false }
        let needle = Array(from.utf8)
        return data.withUnsafeBytes { memmem($0.baseAddress!, $0.count, needle, needle.count) != nil }
    }

    static func isText(_ data: Data) -> Bool { !data.prefix(8192).contains(0) }

    func apply(to path: String, stamp: Stamp) throws {
        if stamp.kind == .symlink {
            guard let target = Files.linkTarget(path), target == from || target.hasPrefix(from + "/") else { return }
            guard unlink(path) == 0, symlink(to + target.dropFirst(from.count), path) == 0 else {
                throw RehearseError.posix("Couldn't update the link \(path)")
            }
            return
        }
        guard stamp.kind == .file, stamp.size > 0, stamp.size <= Self.sizeLimit else { return }
        let url = URL(fileURLWithPath: path)
        var data = try Data(contentsOf: url)
        let needle = Data(from.utf8), replacement = Data(to.utf8)
        guard Self.isText(data), data.range(of: needle) != nil else { return }
        var start = data.startIndex
        while let found = data.range(of: needle, in: start..<data.endIndex) {
            data.replaceSubrange(found, with: replacement)
            start = found.lowerBound + replacement.count
        }
        let writable = stamp.mode & 0o200 != 0
        if !writable { chmod(path, mode_t(stamp.mode | 0o200)) }
        try data.write(to: url)
        if !writable { chmod(path, mode_t(stamp.mode)) }
    }
}

enum Apply {
    static func plan(_ changes: [Change]) -> [Step] {
        func depth(_ path: String) -> Int { path.reduce(0) { $1 == "/" ? $0 + 1 : $0 } }
        let down = changes.sorted { (depth($0.path), $0.path) < (depth($1.path), $1.path) }
        var steps: [Step] = []
        for change in down where !change.modeOnly {
            guard let old = change.oldKind, old != .directory else { continue }
            let replacedInPlace = change.newKind != nil && change.newKind != .directory
            steps.append(replacedInPlace ? .backUp(change.path) : .remove(change.path))
        }
        for change in down.reversed() where change.oldKind == .directory && change.newKind != .directory {
            steps.append(.removeFolder(change.path, mode: change.oldMode))
        }
        let newFolders = down.filter { $0.newKind == .directory && $0.oldKind != .directory }
        for change in newFolders { steps.append(.makeFolder(change.path)) }
        for change in down where !change.modeOnly {
            guard let new = change.newKind, new != .directory else { continue }
            steps.append(.place(change.path, replaces: change.oldKind != nil && change.oldKind != .directory))
        }
        for change in down where change.modeOnly {
            steps.append(.setMode(change.path, old: change.oldMode, new: change.newMode))
        }
        for change in newFolders.reversed() { steps.append(.finishFolder(change.path, mode: change.newMode)) }
        return steps
    }

    /// Runs the steps. If one fails, puts everything back before reporting it.
    static func run(_ steps: [Step], stage: String, target: String, backup: String, rewrite: PathRewrite?) throws {
        for (index, step) in steps.enumerated() {
            do {
                try perform(step, stage: stage, target: target, backup: backup, rewrite: rewrite)
            } catch {
                let leftovers = revert(Array(steps.prefix(index + 1)), target: target, backup: backup)
                let state = leftovers.isEmpty
                    ? "Everything was put back as it was."
                    : "These couldn't be put back: \(leftovers.joined(separator: ", ")). Their earlier versions are in \(backup)."
                throw RehearseError("\(error). \(state)")
            }
        }
    }

    private static func perform(_ step: Step, stage: String, target: String, backup: String, rewrite: PathRewrite?) throws {
        switch step {
        case .remove(let path):
            try Files.makeParents(of: backup + "/" + path)
            try Files.moveItem(from: target + "/" + path, to: backup + "/" + path)
        case .backUp(let path):
            try Files.makeParents(of: backup + "/" + path)
            // A second name for the same file, so undo brings back the original itself.
            let real = target + "/" + path, saved = backup + "/" + path
            guard linkat(AT_FDCWD, real, AT_FDCWD, saved, 0) == 0 || Files.copyItem(from: real, to: saved) else {
                throw RehearseError.posix("Couldn't back up \(path)")
            }
        case .removeFolder(let path, _):
            guard rmdir(target + "/" + path) == 0 else { throw RehearseError.posix("Couldn't remove the folder \(path)") }
        case .makeFolder(let path):
            guard mkdir(target + "/" + path, 0o700) == 0 else { throw RehearseError.posix("Couldn't create the folder \(path)") }
        case .place(let path, let replaces):
            // Built next to its destination, then moved into place in one go.
            let parent = ((target + "/" + path) as NSString).deletingLastPathComponent
            let temporary = parent + "/.rehearse-" + UUID().uuidString
            defer { unlink(temporary) }
            guard Files.copyItem(from: stage + "/" + path, to: temporary), let stamp = Files.stamp(temporary) else {
                throw RehearseError.posix("Couldn't copy \(path)")
            }
            try rewrite?.apply(to: temporary, stamp: stamp)
            if !replaces, Files.exists(target + "/" + path) { throw RehearseError("\(path) already exists") }
            guard rename(temporary, target + "/" + path) == 0 else { throw RehearseError.posix("Couldn't write \(path)") }
        case .setMode(let path, _, let new), .finishFolder(let path, let new):
            guard chmod(target + "/" + path, mode_t(new)) == 0 else {
                throw RehearseError.posix("Couldn't set permissions on \(path)")
            }
        }
    }

    /// Undoes steps, newest first. Safe when only some of them ran, for example after a
    /// crash: each one checks for proof that it happened. Returns what it couldn't restore.
    static func revert(_ steps: [Step], target: String, backup: String) -> [String] {
        var failed: [String] = []
        for step in steps.reversed() {
            switch step {
            case .finishFolder(let path, _):
                if Files.stamp(path, inside: target)?.kind == .directory { chmod(target + "/" + path, 0o700) }
            case .setMode(let path, let old, _):
                if let now = Files.stamp(path, inside: target), now.kind != .symlink { chmod(target + "/" + path, mode_t(old)) }
            case .place(let path, let replaces):
                let saved = backup + "/" + path, real = target + "/" + path
                guard let now = Files.stamp(path, inside: target) else {
                    if replaces, Files.exists(saved) { failed.append(path) }
                    continue
                }
                if replaces {
                    guard let before = Files.stamp(saved), !isSame(now, real, before, saved) else { continue }
                    if (try? Files.moveItem(from: saved, to: real)) == nil { failed.append(path) }
                } else if now.kind != .directory, unlink(real) != 0 {
                    failed.append(path)
                }
            case .makeFolder(let path):
                // Stays if you have put something of your own in it since.
                if Files.stamp(path, inside: target)?.kind == .directory { rmdir(target + "/" + path) }
            case .removeFolder(let path, let mode):
                if !Files.exists(path, inside: target) {
                    if mkdir(target + "/" + path, 0o700) != 0 { failed.append(path) } else { chmod(target + "/" + path, mode_t(mode | 0o300)) }
                }
            case .remove(let path):
                let saved = backup + "/" + path
                guard Files.exists(saved) else { continue }
                if Files.exists(path, inside: target) || (try? Files.moveItem(from: saved, to: target + "/" + path)) == nil {
                    failed.append(path)
                }
            case .backUp:
                continue
            }
        }
        for case .removeFolder(let path, let mode) in steps where Files.stamp(path, inside: target)?.kind == .directory {
            chmod(target + "/" + path, mode_t(mode))
        }
        return failed
    }

    /// Whether a file still matches its backup, meaning it was never replaced.
    private static func isSame(_ a: Stamp, _ pathA: String, _ b: Stamp, _ pathB: String) -> Bool {
        guard a.kind == b.kind, a.mode == b.mode, a.size == b.size, a.modified == b.modified else { return false }
        return a.kind == .symlink ? Files.linkTarget(pathA) == Files.linkTarget(pathB) : Files.sameContent(pathA, pathB)
    }
}
