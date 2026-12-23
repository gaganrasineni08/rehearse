import Darwin
import Foundation

public struct Record: Codable, Sendable {
    public enum State: String, Codable, Sendable { case running, pending, applying, kept, undone }

    public var id: String
    public var state = State.running
    public var root: String
    public var command: [String]
    public var created = Date()
    public var limits: Limits
    public var exitCode: Int32 = 0
    public var seconds: Double = 0
    public var changes: [Change] = []
    public var notices: [Notice] = []
    /// Nil if macOS's log couldn't be read.
    public var attempts: [Attempt]?
    public var check: CheckResult?
    /// The changed files as they were when shown, to notice if something altered them since.
    var seen = Tree()
    var skipped: [String] = []
    var steps: [Step] = []
    var applied = Tree()
}

/// Where rehearsals live on disk.
public struct Store: Sendable {
    public let home: String
    /// Undo is offered for this many of the most recent results you kept.
    public static let undoLimit = 10

    public init(home: String) throws {
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard let real = Files.realPath(home) else { throw RehearseError.posix("Couldn't open \(home)") }
        self.home = real
    }

    func folder(_ id: String) -> String { home + "/" + id }

    /// Newest first.
    public func sessions() -> [Session] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
        return names.compactMap { try? Session(store: self, id: $0) }.sorted { $0.record.created > $1.record.created }
    }

    func newID() -> String {
        let letters = Array("abcdefghjkmnpqrstuvwxyz23456789")
        while true {
            let id = String((0..<5).map { _ in letters.randomElement()! })
            if !Files.exists(folder(id)) { return id }
        }
    }

    /// Forgets results that were undone, and backups past the undo limit.
    public func tidy() {
        let sessions = sessions()
        let old = sessions.filter { $0.record.state == .kept }.dropFirst(Self.undoLimit)
        for session in sessions.filter({ $0.record.state == .undone }) + old { try? session.delete() }
    }
}

public final class Session {
    public private(set) var record: Record
    let store: Store
    public var folder: String { store.folder(record.id) }
    /// Keeps the real folder's name, because tools such as `npm init` read it.
    public var stage: String { folder + "/stage/" + (record.root as NSString).lastPathComponent }
    private var pristine: String { folder + "/pristine/" + (record.root as NSString).lastPathComponent }
    public var backup: String { folder + "/before" }
    private var baseline = Files.Copy()
    private var checkSeconds: TimeInterval = 0

    // MARK: Creating and loading

    /// Copies the folder. Nothing runs yet.
    public init(store: Store, root: String, command: [String], limits: Limits, check: String? = nil) throws {
        self.store = store
        record = Record(id: store.newID(), root: root, command: command, limits: limits)
        do {
            for name in ["", "/stage", "/pristine", "/tmp", "/cache", "/before", "/check"] {
                guard mkdir(folder + name, 0o700) == 0 else { throw RehearseError.posix("Couldn't create \(folder + name)") }
            }
            baseline = try Files.copyTree(from: root, to: stage)
            record.skipped = baseline.skipped
            if let check {
                _ = try Files.copyTree(from: root, to: pristine, scanCopy: false)
                record.check = CheckResult(command: check, passedBefore: false)
            }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode([baseline.original, baseline.copy]).write(to: URL(fileURLWithPath: folder + "/baseline.plist"))
            try save()
        } catch {
            try? delete()
            throw error
        }
    }

    init(store: Store, id: String) throws {
        self.store = store
        let data = try Data(contentsOf: URL(fileURLWithPath: store.folder(id) + "/session.json"))
        record = try JSONDecoder().decode(Record.self, from: data)
        guard record.id == id else { throw RehearseError("This session's record belongs to another one") }
    }

    private func loadBaseline() throws {
        guard baseline.original.isEmpty, baseline.copy.isEmpty else { return }
        let data = try Data(contentsOf: URL(fileURLWithPath: folder + "/baseline.plist"))
        let trees = try PropertyListDecoder().decode([Tree].self, from: data)
        baseline = Files.Copy(original: trees[0], copy: trees[1], skipped: record.skipped)
    }

    private func save() throws {
        try JSONEncoder().encode(record).write(to: URL(fileURLWithPath: folder + "/session.json"), options: .atomic)
    }

    public func delete() throws { try Files.removeOwnFolder(folder, inside: store.home) }

    // MARK: Running

    private func spawn(_ arguments: [String], in copy: String, subfolder: String, temporary: String, tag: String,
                       output: String? = nil) throws -> pid_t {
        let userHome = NSHomeDirectory()
        let writable = [copy, temporary, folder + "/cache"]
        let profile = Sandbox.profile(writable: writable, limits: record.limits, tag: tag, userHome: userHome)
        let runFolder = subfolder.isEmpty ? copy : copy + "/" + subfolder
        let environment = Sandbox.environment(
            ProcessInfo.processInfo.environment, root: record.root, stage: copy, runFolder: runFolder,
            temporary: temporary, cache: folder + "/cache", id: record.id, limits: record.limits)
        let command = arguments.map { Sandbox.redirect($0, from: record.root, to: copy) }
        return try Runner.start(["/usr/bin/sandbox-exec", "-p", profile] + command,
                                .init(folder: runFolder, environment: environment, output: output, ownGroup: output != nil))
    }

    /// Runs the command on the copy and works out what it did.
    public func run(subfolder: String, progress: (String) -> Void = { _ in }) throws {
        if record.check != nil {
            progress("Running your check before the command")
            record.check!.passedBefore = try runCheck(subfolder: subfolder, from: pristine, prepare: { _ in }) ?? false
        }
        let tag = "rehearse-run-" + UUID().uuidString
        let log = SandboxLog(tag: tag, file: folder + "/sandbox.log")
        let started = Date()
        let pid = try spawn(record.command, in: stage, subfolder: subfolder, temporary: folder + "/tmp", tag: tag)
        record.exitCode = Runner.wait(pid).code
        record.seconds = Date().timeIntervalSince(started)
        wasInterrupted = false
        record.attempts = log.finish()
        try review()

        if record.check != nil {
            progress("Running your check on the result")
            let stage = stage
            record.check!.passedAfter = try runCheck(subfolder: subfolder, from: stage, prepare: { _ in }) ?? false
            if record.check!.passedBefore, !record.check!.passedAfter, !record.changes.isEmpty, !wasInterrupted {
                try findCause(subfolder: subfolder, progress: progress)
            }
            wasInterrupted = false
        }
        try settle()
    }

    /// Marks the result as ready for a decision.
    private func settle() throws {
        record.state = .pending
        try save()
    }

    /// For tests that change the copy directly instead of running a command.
    func reviewCopy() throws {
        try review()
        try settle()
    }

    /// Compares the copy with the original and records what differs.
    private func review() throws {
        try loadBaseline()
        let now = try Files.scan(stage)
        record.changes = Changes.find(original: record.root, baseline: baseline, stage: stage, now: now)
        record.seen = now.filter { path, _ in false }
        for change in record.changes { record.seen[change.path] = now[change.path] }
        record.notices = record.changes.isEmpty && record.skipped.isEmpty ? [] : Notices.find(
            record.changes, git: GitView(record.root), stage: stage,
            rewrite: PathRewrite(from: stage, to: record.root), skipped: record.skipped)
    }

    /// Runs the check on a throwaway copy, so whatever it writes never ends up in the result.
    /// Nil means it was stopped early.
    private func runCheck(subfolder: String, from source: String, prepare: (String) throws -> Void) throws -> Bool? {
        let place = folder + "/check/" + UUID().uuidString.prefix(8)
        let copy = place + "/" + (record.root as NSString).lastPathComponent
        for path in [place, place + "/tmp"] { mkdir(path, 0o700) }
        defer { try? Files.removeOwnFolder(place, inside: store.home) }
        _ = try Files.copyTree(from: source, to: copy, scanCopy: false)
        try prepare(copy)
        guard subfolder.isEmpty || Files.exists(copy + "/" + subfolder) else { return false }

        let output = place + "/output"
        let started = Date()
        let pid = try spawn(["/bin/sh", "-c", record.check!.command], in: copy, subfolder: subfolder,
                            temporary: place + "/tmp", tag: "rehearsal-check", output: output)
        // A broken combination may hang, so later runs get a limit based on the first.
        let limit = checkSeconds == 0 ? 600 : max(30, checkSeconds * 5)
        let result = Runner.wait(pid, timeout: limit)
        kill(-pid, SIGKILL)
        if checkSeconds == 0 { checkSeconds = max(0.01, Date().timeIntervalSince(started)) }
        record.check!.runs += 1
        if wasInterrupted { return nil }
        if result.code != 0 {
            let text = String(decoding: (try? Data(contentsOf: URL(fileURLWithPath: output)))?.suffix(4000) ?? Data(), as: UTF8.self)
            record.check!.lastOutput = Sandbox.redirect(text, from: copy, to: record.root)
        }
        return result.code == 0 && !result.timedOut
    }

    private static let searchRuns = 60
    private static let searchSeconds: TimeInterval = 300

    private func findCause(subfolder: String, progress: (String) -> Void) throws {
        let map = UnitMap(record.changes)
        let everything = Set(map.units.indices)
        let output = record.check!.lastOutput
        let deadline = Date().addingTimeInterval(Self.searchSeconds)
        var tries = 0
        let answer = try Blame.search(count: map.units.count) { leftOut in
            if tries >= Self.searchRuns || Date() > deadline || wasInterrupted { return nil }
            tries += 1
            progress("Finding what broke it: try \(tries), leaving out \(leftOut.count) of \(everything.count)")
            let chosen = map.select(everything.subtracting(leftOut))
            return try runCheck(subfolder: subfolder, from: pristine) { copy in
                let backup = (copy as NSString).deletingLastPathComponent + "/before"
                mkdir(backup, 0o700)
                try Apply.run(Apply.plan(chosen), stage: stage, target: copy, backup: backup,
                              rewrite: PathRewrite(from: stage, to: copy))
            }
        }
        record.check!.toBlame = answer.leaveOut.map { map.units[$0].name }
        record.check!.safeCount = everything.count - answer.leaveOut.count
        record.check!.searchFinished = answer.finished
        record.check!.lastOutput = output
    }

    // MARK: Deciding

    public enum Choice: Equatable {
        case everything
        /// Everything except what broke the check.
        case safe
        case only([String])
    }

    func changes(for choice: Choice) throws -> [Change] {
        let map = UnitMap(record.changes)
        switch choice {
        case .everything:
            return record.changes
        case .safe:
            guard let check = record.check, !check.toBlame.isEmpty else {
                throw RehearseError("There's nothing to leave out: no change was found to break a check in this rehearsal.")
            }
            guard check.safeCount > 0 else { throw RehearseError("Nothing would be left to keep.") }
            let blamed = Set(check.toBlame)
            return map.select(Set(map.units.indices.filter { !blamed.contains(map.units[$0].name) }))
        case .only(let paths):
            var chosen = Set<Int>()
            for path in paths {
                let found = map.units(matching: path)
                guard !found.isEmpty else { throw RehearseError("Nothing called \(path) changed in this rehearsal.") }
                chosen.formUnion(found)
            }
            return map.select(chosen)
        }
    }

    /// Copies the chosen changes into the real folder.
    @discardableResult
    public func keep(_ choice: Choice = .everything) throws -> [Change] {
        guard record.state == .pending else { throw RehearseError("This rehearsal is \(record.state.rawValue), so there's nothing to keep.") }
        let reviewed = record.changes, seen = record.seen
        try review()
        guard record.changes == reviewed, record.seen == seen else {
            record.check = nil
            try save()
            throw RehearseError("Something was still changing the copy after you saw the result. Look at it again with: rehearse show \(record.id)")
        }
        let chosen = try changes(for: choice)
        let conflicts = self.conflicts(with: chosen)
        guard conflicts.isEmpty else {
            throw RehearseError("Nothing was kept, because these changed in the real folder since the rehearsal:\n"
                + Self.list(conflicts) + "\nKeep the rest by naming it: rehearse keep \(record.id) --only PATH")
        }
        record.steps = Apply.plan(chosen)
        record.state = .applying
        try save()
        do {
            try Apply.run(record.steps, stage: stage, target: record.root, backup: backup,
                          rewrite: PathRewrite(from: stage, to: record.root))
        } catch {
            record.state = .pending
            record.steps = []
            try save()
            throw error
        }
        for case .place(let path, _) in record.steps { record.applied[path] = Files.stamp(record.root + "/" + path) }
        record.changes = chosen
        record.state = .kept
        try save()
        for name in ["/stage", "/pristine", "/tmp", "/cache", "/check"] {
            try? Files.removeOwnFolder(folder + name, inside: store.home)
        }
        return chosen
    }

    static func list(_ paths: [String]) -> String {
        paths.prefix(10).map { "  " + $0 }.joined(separator: "\n") + (paths.count > 10 ? "\n  and \(paths.count - 10) more" : "")
    }

    /// Chosen paths that someone edited, added or removed in the real folder meanwhile.
    private func conflicts(with changes: [Change]) -> [String] {
        var found = Set<String>()
        for change in changes {
            let real = record.root + "/" + change.path
            let old = baseline.original[change.path], current = Files.stamp(change.path, inside: record.root)
            if let old {
                if !(current?.isSameVersion(as: old) ?? false) { found.insert(change.path) }
            } else if Files.exists(change.path, inside: record.root) {
                found.insert(change.path)
            }
            if change.oldKind == .directory, change.newKind != .directory {
                for name in (try? FileManager.default.contentsOfDirectory(atPath: real)) ?? []
                where baseline.original[change.path + "/" + name] == nil { found.insert(change.path + "/" + name) }
            }
            for parent in ancestors(of: change.path) where baseline.original[parent]?.kind == .directory {
                if Files.stamp(record.root + "/" + parent)?.kind != .directory { found.insert(parent) }
            }
        }
        return found.sorted()
    }

    /// Puts the real folder back as it was before `keep`.
    public func undo() throws {
        guard record.state == .kept || record.state == .applying else {
            throw RehearseError("This rehearsal is \(record.state.rawValue), so there's nothing to undo.")
        }
        if record.state == .kept {
            var edited: [String] = []
            for step in record.steps {
                switch step {
                case .place(let path, _):
                    guard let applied = record.applied[path], let current = Files.stamp(path, inside: record.root),
                          current.size == applied.size, current.modified == applied.modified,
                          current.kind == applied.kind, current.inode == applied.inode else { edited.append(path); continue }
                case .remove(let path):
                    if Files.exists(path, inside: record.root), record.applied[path] == nil,
                       !record.steps.contains(.makeFolder(path)) { edited.append(path) }
                default: continue
                }
            }
            guard edited.isEmpty else {
                throw RehearseError("Nothing was undone, because you've changed these since:\n" + Self.list(edited)
                    + "\nThe earlier versions are in \(backup)")
            }
        }
        let failed = Apply.revert(record.steps, target: record.root, backup: backup)
        guard failed.isEmpty else {
            throw RehearseError("Some items couldn't be put back:\n" + Self.list(failed) + "\nTheir earlier versions are in \(backup)")
        }
        record.state = .undone
        try save()
    }
}

// MARK: Choosing a folder

public enum Project {
    /// The folder to copy: the enclosing git project, or the current folder.
    public static func locate(from current: String, userHome: String, store: Store) throws -> (root: String, subfolder: String) {
        guard let here = Files.realPath(current), let home = Files.realPath(userHome) else {
            throw RehearseError.posix("Couldn't open \(current)")
        }
        var root = here, candidate = here
        while candidate != home, candidate != "/" {
            if Files.exists(candidate + "/.git") { root = candidate; break }
            candidate = (candidate as NSString).deletingLastPathComponent
        }
        if root == "/" || home == root || home.hasPrefix(root + "/") || (store.home + "/").hasPrefix(root + "/") {
            throw RehearseError("\(root) is too broad to rehearse in. Go into a project folder first.")
        }
        if root.hasPrefix(store.home + "/") { throw RehearseError("This is already a rehearsal copy.") }
        return (root, here == root ? "" : String(here.dropFirst(root.count + 1)))
    }
}
