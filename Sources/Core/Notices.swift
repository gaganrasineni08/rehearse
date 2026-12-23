import Foundation

/// A consequence worth knowing before keeping a result.
public struct Notice: Codable, Equatable, Sendable {
    public enum Level: String, Codable, Sendable { case danger, warning, note }
    public var level: Level
    public var text: String
    public var paths: [String] = []
}

/// What git could bring back, asked before anything in the real folder changes.
struct GitView {
    var tracked = Set<String>()
    /// Tracked files whose latest edits aren't committed.
    var edited = Set<String>()
    /// New files git hasn't been told about, leaving out ignored ones.
    var untracked = Set<String>()

    init?(_ root: String) {
        guard Files.exists(root + "/.git"), let files = Self.git(root, ["ls-files", "-z"]) else { return nil }
        tracked = files
        edited = Self.git(root, ["diff", "--no-ext-diff", "--name-only", "--no-renames", "-z", "HEAD"]) ?? files
        untracked = Self.git(root, ["ls-files", "-z", "--others", "--exclude-standard"]) ?? []
    }

    private static func git(_ root: String, _ arguments: [String]) -> Set<String>? {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root, "-c", "core.fsmonitor=false"] + arguments
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
            .merging(["GIT_OPTIONAL_LOCKS": "0"]) { $1 }
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return Set(data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
    }
}

enum Notices {
    static func find(_ changes: [Change], git: GitView?, stage: String, rewrite: PathRewrite, skipped: [String]) -> [Notice] {
        var notices: [Notice] = []
        func files(_ count: Int) -> String { count == 1 ? "1 file" : "\(count) files" }

        if changes.contains(where: { $0.action == .deleted && [".git", ".git/HEAD", ".git/objects"].contains($0.path) }) {
            notices.append(Notice(level: .danger, text: "Deletes this project's git history"))
        }
        let lost = changes.filter {
            !$0.isFolder && !$0.modeOnly && $0.action != .added && $0.path != ".git" && !$0.path.hasPrefix(".git/")
        }
        let deleted = lost.filter { $0.action == .deleted }
        if let git {
            let unsaved = lost.filter {
                git.edited.contains($0.path) || git.untracked.contains($0.path)
                    || (!git.tracked.contains($0.path) && isPrivateSettings($0.path))
            }.map(\.path)
            if !unsaved.isEmpty {
                notices.append(Notice(level: .danger, text: "Git can't restore your current version of \(files(unsaved.count))", paths: unsaved))
            }
            let reported = Set(unsaved)
            let ignored = deleted.filter { !git.tracked.contains($0.path) && !reported.contains($0.path) }.count
            if ignored > 0 {
                notices.append(Notice(level: .note, text: "Git ignores \(files(ignored)) of those deleted, so it can't restore \(ignored == 1 ? "it" : "them")"))
            }
        } else if !deleted.isEmpty {
            notices.append(Notice(level: .danger, text: "This folder isn't in git, so git can't restore the \(files(deleted.count)) deleted"))
        }

        let hooks = changes.filter { $0.path.hasPrefix(".git/hooks/") && !$0.isFolder && $0.action != .deleted }.map(\.path)
        if !hooks.isEmpty {
            notices.append(Notice(level: .warning, text: "Adds or changes git hooks, which run by themselves when you use git", paths: hooks))
        }
        if changes.contains(where: { $0.path == ".git/config" && $0.action == .modified }) {
            notices.append(Notice(level: .warning, text: "Changes this project's git settings", paths: [".git/config"]))
        }
        let stuck = changes.filter {
            // Python's cache files only mention it for error messages, and it does no harm there.
            $0.newKind == .file && !$0.modeOnly && $0.newSize < 64 << 20 && !$0.path.hasSuffix(".pyc") && rewrite.isStuck(in: stage + "/" + $0.path)
        }.map(\.path)
        if !stuck.isEmpty {
            notices.append(Notice(level: .warning, text: "\(files(stuck.count)) remember the rehearsal folder and may need rebuilding after you keep them", paths: stuck))
        }
        if !skipped.isEmpty {
            notices.append(Notice(level: .warning, text: "\(files(skipped.count)) couldn't be copied, so the command didn't see them", paths: skipped))
        }
        return notices
    }

    private static func isPrivateSettings(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return name == ".env" || name.hasPrefix(".env.")
    }
}
