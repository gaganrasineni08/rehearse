import Darwin
import Foundation

// A small test runner, because Swift Testing needs a working package manager,
// and Rehearse is meant to build with only the Command Line Tools.
//
// Every file these tests touch is inside one new temporary folder. `Fixture.path`
// refuses anything else, and nothing here calls Rehearse's own delete on other paths.

struct Failure: Error, CustomStringConvertible { let description: String }

func expect(_ condition: Bool, _ message: String, line: Int = #line) throws {
    if !condition { throw Failure(description: "line \(line): \(message)") }
}

func expectError(_ part: String, line: Int = #line, _ work: () throws -> Void) throws {
    do { try work() } catch {
        return try expect("\(error)".contains(part), "expected an error with \"\(part)\", got: \(error)", line: line)
    }
    throw Failure(description: "line \(line): expected an error with \"\(part)\"")
}

let testFolder: String = {
    var template = Array((NSTemporaryDirectory() + "rehearse-tests-XXXXXX").utf8CString)
    return Files.realPath(String(cString: mkdtemp(&template)))!
}()

/// A pretend project with its own Rehearse storage, inside the test folder.
struct Fixture {
    let root: String, base: String, store: Store

    init(_ files: [String: String] = [:]) throws {
        base = testFolder + "/" + UUID().uuidString
        root = base + "/project"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        store = try Store(home: base + "/home")
        for (path, text) in files { try write(path, text) }
    }

    func path(_ item: String, in folder: String? = nil) throws -> String {
        let full = (folder ?? root) + "/" + item
        try expect(Files.isOwnFolder(full, inside: testFolder), "\(full) is outside the test folder")
        return full
    }

    func write(_ item: String, _ text: String, in folder: String? = nil) throws {
        let full = try path(item, in: folder)
        try Files.makeParents(of: full)
        try Data(text.utf8).write(to: URL(fileURLWithPath: full))
    }

    func take(_ item: String, in folder: String? = nil) throws {
        try FileManager.default.removeItem(atPath: path(item, in: folder))
    }

    func link(_ item: String, to target: String, in folder: String? = nil) throws {
        try expect(symlink(target, path(item, in: folder)) == 0, "couldn't link \(item)")
    }

    func read(_ item: String, in folder: String? = nil) -> String? {
        try? String(contentsOfFile: (folder ?? root) + "/" + item, encoding: .utf8)
    }

    func session(_ command: [String] = ["/usr/bin/true"]) throws -> Session {
        try Session(store: store, root: root, command: command, limits: Limits())
    }

    /// Everything about a folder that a person would notice.
    func snapshot(_ folder: String? = nil) throws -> [String: String] {
        let folder = folder ?? root
        var result: [String: String] = [:]
        try Files.walk(folder) { item, stamp in
            let full = folder + "/" + item
            switch stamp.kind {
            case .directory: result[item] = "folder \(stamp.mode)"
            case .symlink: result[item] = "link \(Files.linkTarget(full) ?? "?")"
            case .file: result[item] = "file \(stamp.mode) \(FileManager.default.contents(atPath: full)?.base64EncodedString() ?? "?")"
            }
        }
        return result
    }
}

nonisolated(unsafe) var tests: [(String, () throws -> Void)] = []
func test(_ name: String, _ body: @escaping () throws -> Void) { tests.append((name, body)) }

// MARK: Keep and undo

test("keep applies every kind of change, and undo reverses it") {
    let f = try Fixture(["a.txt": "one", "b.txt": "two", "old/x": "x", "old/deep/y": "y", "run.sh": "#!/bin/sh"])
    try f.link("link", to: "a.txt")
    let before = try f.snapshot()
    let s = try f.session()
    try f.write("a.txt", "changed", in: s.stage)
    try f.write("new/deep/n.txt", "new", in: s.stage)
    mkdir(try f.path("empty", in: s.stage), 0o755)
    try f.take("old", in: s.stage)
    chmod(try f.path("run.sh", in: s.stage), 0o755)
    try f.take("link", in: s.stage)
    try f.link("link", to: "b.txt", in: s.stage)
    let after = try f.snapshot(s.stage)
    try s.reviewCopy()
    try expect(try f.snapshot() == before, "rehearsing changed the real folder")
    try s.keep()
    try expect(try f.snapshot() == after, "the kept result differs from the copy")
    try Session(store: f.store, id: s.record.id).undo()
    try expect(try f.snapshot() == before, "undo didn't restore the folder")
}

test("items can turn into a different kind and back") {
    let f = try Fixture(["file": "f", "folder/a": "a", "folder/b/c": "c", "other/z": "z"])
    let before = try f.snapshot()
    let s = try f.session()
    for item in ["file", "folder", "other"] { try f.take(item, in: s.stage) }
    try f.write("file/inside", "i", in: s.stage)
    try f.write("folder", "now a file", in: s.stage)
    try f.link("other", to: "file", in: s.stage)
    let after = try f.snapshot(s.stage)
    try s.reviewCopy()
    try s.keep()
    try expect(try f.snapshot() == after, "kept result differs")
    try s.undo()
    try expect(try f.snapshot() == before, "undo differs")
}

test("keep refuses files you edited meanwhile, and can keep the others") {
    let f = try Fixture(["a": "1", "b": "1"])
    let s = try f.session()
    try f.write("a", "theirs", in: s.stage)
    try f.write("b", "theirs", in: s.stage)
    try s.reviewCopy()
    try f.write("a", "mine!!")
    try expectError("changed in the real folder") { try s.keep() }
    try expect(f.read("a") == "mine!!" && f.read("b") == "1", "a refused keep changed something")
    try s.keep(.only(["b"]))
    try expect(f.read("a") == "mine!!" && f.read("b") == "theirs", "keeping one file went wrong")
}

test("keep refuses to overwrite a file you created meanwhile") {
    let f = try Fixture(["a": "1"])
    let s = try f.session()
    try f.write("n", "theirs", in: s.stage)
    try s.reviewCopy()
    try f.write("n", "mine")
    try expectError("changed in the real folder") { try s.keep() }
    try expect(f.read("n") == "mine", "overwrote a new file")
}

test("keep refuses to delete a folder you added to meanwhile") {
    let f = try Fixture(["d/a": "1"])
    let s = try f.session()
    try f.take("d", in: s.stage)
    try s.reviewCopy()
    try f.write("d/mine", "mine")
    try expectError("d/mine") { try s.keep() }
    try expect(f.read("d/mine") == "mine" && f.read("d/a") == "1", "lost something")
}

test("undo refuses to overwrite what you changed since") {
    let f = try Fixture(["a": "1", "gone": "g"])
    let s = try f.session()
    try f.write("a", "2", in: s.stage)
    try f.take("gone", in: s.stage)
    try s.reviewCopy()
    try s.keep()
    try f.write("a", "my later work")
    try expectError("you've changed these since") { try s.undo() }
    try expect(f.read("a") == "my later work" && f.read("gone") == nil, "a refused undo changed something")
}

test("a folder swapped for a link doesn't lead changes elsewhere") {
    let f = try Fixture(["d/a": "1"])
    let elsewhere = f.base + "/elsewhere"
    try f.write("a", "precious", in: elsewhere)
    let s = try f.session()
    try f.take("d", in: s.stage)
    try f.link("d", to: elsewhere, in: s.stage)
    try s.reviewCopy()
    try s.keep()
    try expect(f.read("a", in: elsewhere) == "precious", "changed a file elsewhere")
    try s.undo()
    try expect(f.read("d/a") == "1" && f.read("a", in: elsewhere) == "precious", "undo went elsewhere")
}

test("keep refuses when a real folder became a link meanwhile") {
    let f = try Fixture(["d/a": "1"])
    let elsewhere = f.base + "/elsewhere"
    try f.write("a", "1", in: elsewhere)
    let s = try f.session()
    try f.write("d/new", "n", in: s.stage)
    try s.reviewCopy()
    try f.take("d")
    try f.link("d", to: elsewhere)
    try expectError("changed in the real folder") { try s.keep() }
    try expect(f.read("new", in: elsewhere) == nil, "wrote through a link")
}

test("a failure partway through puts everything back") {
    let f = try Fixture(["a": "1", "locked/b": "1", "z": "1"])
    let s = try f.session()
    for name in ["a", "locked/b", "z"] { try f.write(name, "2", in: s.stage) }
    try f.write("new", "n", in: s.stage)
    try s.reviewCopy()
    chmod(try f.path("locked"), 0o555)
    let before = try f.snapshot()
    try expectError("put back as it was") { try s.keep() }
    try expect(try f.snapshot() == before, "left the folder half changed")
    chmod(try f.path("locked"), 0o755)
    try s.keep()
    try expect(f.read("a") == "2" && f.read("new") == "n", "couldn't keep after a failure")
}

test("stopping after any step can be undone") {
    for stop in 0...20 {
        let f = try Fixture(["a": "1", "b": "1", "old/x": "x", "old/y/z": "z", "t": "t"])
        let elsewhere = f.base + "/elsewhere"
        try f.write("u", "precious", in: elsewhere)
        try f.link("l", to: elsewhere)
        let before = try f.snapshot()
        let s = try f.session()
        try f.write("a", "2", in: s.stage)
        try f.write("n/m", "n", in: s.stage)
        for item in ["old", "b", "t"] { try f.take(item, in: s.stage) }
        try f.write("t/u", "u", in: s.stage)
        try f.take("l", in: s.stage)
        try f.write("l/u", "a link turned into a folder", in: s.stage)
        try s.reviewCopy()
        let steps = Apply.plan(s.record.changes)
        try Apply.run(Array(steps.prefix(stop)), stage: s.stage, target: f.root, backup: s.backup, rewrite: nil)
        let left = Apply.revert(steps, target: f.root, backup: s.backup)
        try expect(left.isEmpty, "stop \(stop): couldn't restore \(left)")
        try expect(try f.snapshot() == before, "stop \(stop): not restored")
        try expect(f.read("u", in: elsewhere) == "precious", "stop \(stop): changed a file elsewhere")
    }
}

test("random edits always keep and undo exactly") {
    for round in 0..<150 {
        let f = try Fixture()
        let names = ["a", "b", "c", "d"]
        func scramble(_ folder: String) throws {
            for _ in 0..<25 {
                let item = (0..<Int.random(in: 1...3)).map { _ in names.randomElement()! }.joined(separator: "/")
                let blocked = ancestors(of: item).contains { Files.stamp(folder + "/" + $0).map { $0.kind != .directory } ?? false }
                if blocked { continue }
                let full = try f.path(item, in: folder), now = Files.stamp(full)
                switch Int.random(in: 0..<7) {
                case 0...2:
                    if now?.kind == .symlink { try f.take(item, in: folder) }
                    if now?.kind != .directory { try f.write(item, "\(Int.random(in: 0..<4))", in: folder) }
                case 3: if now != nil { try f.take(item, in: folder) }
                case 4: if now == nil { try FileManager.default.createDirectory(atPath: full, withIntermediateDirectories: true) }
                case 5: if now == nil, !item.contains("/") { try f.link(item, to: names.randomElement()!, in: folder) }
                default: if let now, now.kind != .symlink { chmod(full, [0o700, 0o755, 0o744].randomElement()!) }
                }
            }
        }
        try scramble(f.root)
        let before = try f.snapshot()
        let s = try f.session()
        try scramble(s.stage)
        let after = try f.snapshot(s.stage)
        try s.reviewCopy()
        let map = UnitMap(s.record.changes)
        try expect(map.select(Set(map.units.indices)) == s.record.changes, "round \(round): choosing every unit isn't everything")
        // Any combination of units has to work, or the search couldn't try it.
        let some = Set(map.units.indices.filter { _ in Bool.random() })
        let scratch = try f.path("scratch", in: f.base), spare = try f.path("spare", in: f.base)
        mkdir(spare, 0o700)
        _ = try Files.copyTree(from: f.root, to: scratch, scanCopy: false)
        try Apply.run(Apply.plan(map.select(some)), stage: s.stage, target: scratch, backup: spare, rewrite: nil)
        if s.record.changes.isEmpty { continue }
        try s.keep()
        try expect(try f.snapshot() == after, "round \(round): keep differs")
        try s.undo()
        try expect(try f.snapshot() == before, "round \(round): undo differs")
    }
}

// MARK: Noticing changes

test("a result that changed after you saw it isn't kept") {
    let f = try Fixture(["a": "1"])
    let s = try f.session()
    try f.write("a", "2", in: s.stage)
    try s.reviewCopy()
    try f.write("a", "3", in: s.stage)
    try expectError("still changing") { try s.keep() }
    try expect(f.read("a") == "1", "kept something unseen")
}

test("an edit is found even if its size and date match") {
    let f = try Fixture(["a": "1111"])
    let s = try f.session()
    let full = try f.path("a", in: s.stage)
    var info = stat()
    lstat(full, &info)
    try f.write("a", "2222", in: s.stage)
    var times = [info.st_atimespec, info.st_mtimespec]
    utimensat(AT_FDCWD, full, &times, 0)
    try s.reviewCopy()
    try expect(s.record.changes.map(\.path) == ["a"], "missed the edit")
}

test("saving a file unchanged isn't a change") {
    let f = try Fixture(["a": "1", "d/b": "1"])
    let s = try f.session()
    try f.write("a", "1", in: s.stage)
    try f.write("d/b", "1", in: s.stage)
    try s.reviewCopy()
    try expect(s.record.changes.isEmpty, "reported \(s.record.changes.map(\.path))")
}

test("files that mention the copy's location are corrected") {
    let f = try Fixture(["a": "1"])
    let s = try f.session()
    try f.write("config", "home=\(s.stage)/bin and \(s.stage)", in: s.stage)
    try f.link("link", to: s.stage + "/a", in: s.stage)
    try s.reviewCopy()
    try s.keep()
    try expect(f.read("config") == "home=\(f.root)/bin and \(f.root)", "text wasn't corrected")
    try expect(Files.linkTarget(f.root + "/link") == f.root + "/a", "link wasn't corrected")
}

test("large new folders and git's own data are single units") {
    let f = try Fixture(["a": "1", ".git/HEAD": "x"])
    let s = try f.session()
    for number in 0..<60 { try f.write("node_modules/p\(number)/i.js", "x", in: s.stage) }
    for number in 0..<5 { try f.write("src/\(number).js", "x", in: s.stage) }
    try f.write(".git/HEAD", "y", in: s.stage)
    try f.write(".git/objects/1", "y", in: s.stage)
    try s.reviewCopy()
    let names = UnitMap(s.record.changes).units.map(\.name)
    try expect(names.sorted() == [".git", "node_modules"] + (0..<5).map { "src/\($0).js" }, "got \(names)")
}

test("git warnings name work that git can't restore") {
    let f = try Fixture(["done": "1", "edited": "1", ".gitignore": "ignored\n.env\n"])
    func git(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", f.root, "-c", "user.name=t", "-c", "user.email=t@example.invalid"] + arguments
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
    }
    try git("init", "-q")
    try git("add", "-A")
    try git("commit", "-qm", "x")
    try f.write("edited", "2")
    try f.write("untracked", "u")
    try f.write("ignored", "i")
    try f.write(".env", "KEY=1")
    let s = try f.session()
    for name in ["done", "edited", "untracked", "ignored", ".env"] { try f.take(name, in: s.stage) }
    try f.write(".git/hooks/pre-commit", "x", in: s.stage)
    try s.reviewCopy()
    let danger = s.record.notices.first { $0.level == .danger }
    try expect(danger?.paths == [".env", "edited", "untracked"], "got \(s.record.notices)")
    try expect(s.record.notices.contains { $0.paths == [".git/hooks/pre-commit"] }, "missed the hook")
}

// MARK: Running commands

test("writes outside the copy are blocked and listed") {
    let f = try Fixture(["a": "1"])
    let elsewhere = f.base + "/elsewhere"
    try f.write("t", "1", in: elsewhere)
    let script = "echo in > made; echo x > '\(elsewhere)/t'; echo x > '\(elsewhere)/new file'; echo y > '\(f.root)/redirected'"
    let s = try f.session(["/bin/sh", "-c", script])
    try s.run(subfolder: "")
    try expect(f.read("t", in: elsewhere) == "1" && f.read("new file", in: elsewhere) == nil, "wrote elsewhere")
    try expect(try f.snapshot().keys.sorted() == ["a"], "wrote to the real folder")
    try expect(s.record.changes.map(\.path) == ["made", "redirected"], "changes: \(s.record.changes.map(\.path))")
    let targets = s.record.attempts.map { Set($0.map(\.target)) }
    try expect(targets == [elsewhere + "/t", elsewhere + "/new file"], "attempts: \(String(describing: targets))")
}

test("the check finds the culprit in a real run, and the safe part is kept") {
    let f = try Fixture(["one": "1", "two": "2"])
    let s = try Session(store: f.store, root: f.root, command: ["/bin/sh", "-c", "echo good > one; echo BAD > two; echo helper > three"],
                        limits: Limits(), check: "echo junk > leftover; ! grep -q BAD two")
    try s.run(subfolder: "")
    let check = s.record.check!
    try expect(check.passedBefore && !check.passedAfter && check.toBlame == ["two"] && check.safeCount == 2, "got \(check)")
    try s.keep(.safe)
    try expect(try f.snapshot().keys.sorted() == ["one", "three", "two"], "kept the wrong files")
    try expect(f.read("one") == "good\n" && f.read("two") == "2", "kept the wrong contents")
}

// MARK: The search

test("the search always finds a smallest passing answer") {
    for _ in 0..<2000 {
        let count = Int.random(in: 1...24)
        // Each fault breaks the check when all of its changes are present.
        let faults = (0..<Int.random(in: 1...3)).map { _ in Set((0..<Int.random(in: 1...2)).map { _ in Int.random(in: 0..<count) }) }
        // And some changes only work together with another one.
        let needs = (0..<Int.random(in: 0...3)).map { _ in (Int.random(in: 0..<count), Int.random(in: 0..<count)) }
        func passes(_ leftOut: Set<Int>) -> Bool {
            let kept = Set(0..<count).subtracting(leftOut)
            return !faults.contains { $0.isSubset(of: kept) } && !needs.contains { kept.contains($0.0) && !kept.contains($0.1) }
        }
        let answer = Blame.search(count: count) { passes($0) }
        try expect(answer.finished && passes(Set(answer.leaveOut)), "answer doesn't pass")
        for item in answer.leaveOut where answer.leaveOut.count > 1 {
            try expect(!passes(Set(answer.leaveOut).subtracting([item])), "answer isn't minimal")
        }
    }
}

test("the search blames the bad file, not one that needs another") {
    // 0 needs 1, and 7 is the bug.
    var runs = 0
    let answer = Blame.search(count: 14) { leftOut in
        runs += 1
        return leftOut.contains(7) && !(leftOut.contains(1) && !leftOut.contains(0))
    }
    try expect(answer.leaveOut == [7], "blamed \(answer.leaveOut)")
    try expect(runs < 20, "took \(runs) runs")
}

test("a search that runs out of time still gives a passing answer") {
    var left = 3
    let answer = Blame.search(count: 16) { leftOut -> Bool? in
        left -= 1
        return left < 0 ? nil : leftOut.contains(5)
    }
    try expect(!answer.finished && answer.leaveOut.contains(5), "got \(answer)")
}

// MARK: Rules, checked without running anything

test("only paths inside Rehearse's storage count as its own") {
    let home = "/Users/sam/.rehearse"
    for path in [home + "/abc", home + "/abc/stage/project"] {
        try expect(Files.isOwnFolder(path, inside: home), "refused \(path)")
    }
    for path in ["/", "", home, home + "/", home + "2/abc", "/Users/sam", home + "/..", home + "/x/../../y", home + "/./x", home + "//x", "x/" + home] {
        try expect(!Files.isOwnFolder(path, inside: home), "accepted \(path)")
    }
    for home in ["", "/", "/Users"] { try expect(!Files.isOwnFolder(home + "/x", inside: home), "accepted storage at \(home)") }
}

test("folder names are quoted in the sandbox rules") {
    let name = "/w/a\"b) (allow file-write*) \\ c"
    let profile = Sandbox.profile(writable: [name], limits: Limits(), tag: "t", userHome: "/Users/sam")
    try expect(profile.contains(#"(subpath "/w/a\"b) (allow file-write*) \\ c")"#), "not quoted:\n\(profile)")
}

test("paths are only redirected when they match whole folders") {
    let result = Sandbox.redirect("/a/app/x:/a/apple:/a/app:/a/app-2", from: "/a/app", to: "/S")
    try expect(result == "/S/x:/a/apple:/S:/a/app-2", "got \(result)")
}

test("secrets are left out of the environment when asked") {
    var limits = Limits()
    limits.hideSecrets = true
    let result = Sandbox.environment(["GITHUB_TOKEN": "x", "AWS_SECRET_ACCESS_KEY": "x", "PATH": "/bin"], root: "/r", stage: "/s",
                                     runFolder: "/s", temporary: "/t", cache: "/c", id: "i", limits: limits)
    try expect(result["GITHUB_TOKEN"] == nil && result["AWS_SECRET_ACCESS_KEY"] == nil && result["PATH"] == "/bin", "got \(result.keys)")
}

test("broad folders are refused, and git projects are found") {
    let f = try Fixture(["p/.git/HEAD": "x", "p/sub/a": "1", "plain/b": "1"])
    func locate(_ path: String) throws -> (root: String, subfolder: String) { try Project.locate(from: path, userHome: f.root, store: f.store) }
    for path in ["/", f.root, f.base] { try expectError("too broad") { _ = try locate(path) } }
    let inside = try locate(f.root + "/p/sub")
    try expect(inside.root == f.root + "/p" && inside.subfolder == "sub", "got \(inside)")
    try expect(try locate(f.root + "/plain").root == f.root + "/plain", "wrong plain folder")
}

// Tests spend most of their time waiting on macOS, so they run side by side.
let filter = CommandLine.arguments.dropFirst().first
let chosen = tests.filter { filter == nil || $0.0.contains(filter!) }
let lock = NSLock()
nonisolated(unsafe) var failures = 0
DispatchQueue.concurrentPerform(iterations: chosen.count) { index in
    let (name, body) = chosen[index]
    var problem: String?
    do { try body() } catch { problem = "\(error)" }
    lock.lock()
    print(problem == nil ? "ok    \(name)" : "FAIL  \(name)\n      \(problem!)")
    if problem != nil { failures += 1 }
    lock.unlock()
}
// The test folder is left for macOS to clear with its other temporary files.
print("\n\(chosen.count - failures) of \(chosen.count) passed")
exit(failures == 0 && !chosen.isEmpty ? 0 : 1)
