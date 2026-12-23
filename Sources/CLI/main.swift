import Darwin
import Foundation

let version = "0.1.0"
let help = """
Rehearse runs a command on a copy of your folder, shows what it would change,
and lets you keep the result or throw it away.

  rehearse [options] COMMAND …       Rehearse a command
  rehearse [options] -c 'A | B'      Rehearse a line of shell

Options, before the command:
  --check 'TEST'     Run this before and after. If the command breaks it, find
                     the changes to blame and offer to keep the rest
  --offline          Block the network, except this Mac itself
  --no-secrets       Hide SSH keys, cloud logins, browser data and secret-looking
                     environment variables
  --allow PATH       Let the command really change PATH, outside the folder
  --later            Don't ask what to do; decide afterwards
  --json             Print the result as JSON, and don't ask

Afterwards (ID is optional, and defaults to the latest in this folder):
  rehearse list                      Rehearsals waiting for a decision, and kept ones
  rehearse show [ID] [--all]         Show a result again
  rehearse diff [ID] [PATH …]        Show it line by line
  rehearse keep [ID]                 Copy the result into the real folder
           --safe                    …without the changes that broke the check
           --only PATH               …just this file or folder (repeatable)
  rehearse discard [ID | --all]      Throw it away
  rehearse undo [ID]                 Reverse a result you kept

If your command shares a name with one of these, put -- in front: rehearse -- diff a b
"""

func fail(_ message: String, code: Int32 = 2) -> Never {
    Terminal.progress("")
    Terminal.complain(Terminal.paint("rehearse: ", .red) + message)
    exit(code)
}

struct JSONResult: Encodable {
    struct File: Encodable { var path: String, action: String }
    var id: String, folder: String, command: [String], state: String, exitCode: Int32, seconds: Double
    var changes: [File], notices: [Notice], attempts: [Attempt]?, check: CheckResult?

    init(_ record: Record) {
        id = record.id; folder = record.root; command = record.command; state = record.state.rawValue
        exitCode = record.exitCode; seconds = record.seconds
        changes = record.changes.filter { !$0.isFolder }.map { File(path: $0.path, action: $0.action.rawValue) }
        notices = record.notices; attempts = record.attempts; check = record.check
    }
}

func printJSON(_ record: Record) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    print(String(decoding: try encoder.encode(JSONResult(record)), as: UTF8.self))
}

func keep(_ session: Session, _ choice: Session.Choice) throws {
    let kept = try session.keep(choice)
    let files = kept.filter { !$0.isFolder }.count
    print("  " + Terminal.paint("Kept \(files == 0 ? count(kept.count, "folder") : count(files, "file"))", .green)
        + " in \(short(session.record.root)). Changed your mind? " + Terminal.paint("rehearse undo \(session.record.id)", .bold))
}

func decide(_ session: Session) throws {
    let check = session.record.check
    let canSplit = check.map { !$0.toBlame.isEmpty && $0.safeCount > 0 } ?? false
    var options = [("k", canSplit ? "keep everything" : "keep")]
    if canSplit { options.insert(("s", "keep the \(check!.safeCount) that pass"), at: 0) }
    options += [("v", "view line by line"), ("d", "discard"), ("l", "later")]
    while true {
        print("\n  " + options.map { Terminal.paint("[\($0.0)]", .bold, .cyan) + " " + $0.1 }.joined(separator: "   ") + "  ", terminator: "")
        fflush(stdout)
        let key = Terminal.readKey()
        print("\n")
        switch key {
        case "k": return try keep(session, .everything)
        case "s" where canSplit: return try keep(session, .safe)
        case "v": Terminal.page(try diffText(session, only: []))
        case "d":
            try session.delete()
            return print("  Discarded. Nothing changed.")
        case "l", nil: return remind(session)
        default: continue
        }
    }
}

func remind(_ session: Session) {
    print("  Waiting for you: " + Terminal.paint("rehearse keep \(session.record.id)", .bold)
        + "  or  " + Terminal.paint("rehearse discard \(session.record.id)", .bold))
}

func find(_ command: String, from folder: String) -> Bool {
    if command.contains("/") {
        return access(command.hasPrefix("/") ? command : folder + "/" + command, X_OK) == 0
    }
    return (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":").contains {
        access($0 + "/" + command, X_OK) == 0
    }
}

func rehearse(_ arguments: [String], store: Store) throws -> Int32 {
    var rest = arguments[...], limits = Limits(), check: String?, shell = false, later = false, json = false
    func value(_ option: String) -> String {
        guard let next = rest.popFirst() else { fail("\(option) needs a value after it.") }
        return next
    }
    options: while let option = rest.first, option.hasPrefix("-") {
        rest.removeFirst()
        switch option {
        case "--": break options
        case "--check": check = value(option)
        case "--offline": limits.offline = true
        case "--no-secrets": limits.hideSecrets = true
        case "--later": later = true
        case "--json": json = true
        case "--allow":
            let path = URL(fileURLWithPath: (value(option) as NSString).expandingTildeInPath).path
            guard let real = realpath(path, nil) else { fail("Can't allow \(path), because it doesn't exist.") }
            limits.allowed.append(String(cString: real))
            free(real)
        case "-c":
            shell = true
            break options
        default: fail("There's no option called \(option). See: rehearse help")
        }
    }
    guard !rest.isEmpty else { fail(shell ? "-c needs a line of shell after it." : "What should I rehearse? See: rehearse help") }
    if ProcessInfo.processInfo.environment["REHEARSE"] != nil { fail("This is already running inside a rehearsal.") }

    let current = FileManager.default.currentDirectoryPath
    let (root, subfolder) = try Project.locate(from: current, userHome: NSHomeDirectory(), store: store)
    for path in limits.allowed where root == path || root.hasPrefix(path + "/") || path.hasPrefix(root + "/") {
        fail("--allow is for places outside \(short(root)). Inside it, changes always wait for you.")
    }
    let command = shell ? ["/bin/sh", "-c"] + rest : Array(rest)
    guard find(command[0], from: current) else { fail("There's no command called \(command[0]).", code: 127) }

    store.tidy()
    Terminal.progress("Copying \(short(root))")
    let session = try Session(store: store, root: root, command: command, limits: limits, check: check)
    signal(SIGINT) { _ in wasInterrupted = true }
    // The command draws on the terminal too, so clear our line before it starts.
    if check == nil { Terminal.progress("") }
    do {
        try session.run(subfolder: subfolder) { Terminal.progress($0) }
    } catch {
        try? session.delete()
        throw error
    }
    Terminal.progress("")
    signal(SIGINT, SIG_DFL)

    let record = session.record
    if json {
        try printJSON(record)
    } else {
        print(Report(record: record).text(all: false), terminator: "")
        if record.changes.isEmpty {
            print()
        } else if later || !Terminal.isInteractive {
            print()
            remind(session)
        } else {
            try decide(session)
        }
    }
    if record.changes.isEmpty { try session.delete() }
    return record.exitCode
}

func pick(_ id: String?, _ states: [Record.State], _ purpose: String, store: Store) throws -> Session {
    let sessions = store.sessions().filter { states.contains($0.record.state) }
    if let id {
        guard let session = sessions.first(where: { $0.record.id == id }) else { fail("There's no rehearsal \(id) to \(purpose). See: rehearse list") }
        return session
    }
    let here = realpath(FileManager.default.currentDirectoryPath, nil).map { path in
        defer { free(path) }
        return String(cString: path)
    } ?? ""
    guard let session = sessions.first(where: { here == $0.record.root || here.hasPrefix($0.record.root + "/") }) else {
        fail("There's no rehearsal to \(purpose) in this folder. See: rehearse list")
    }
    return session
}

func main() throws -> Int32 {
    var arguments = Array(CommandLine.arguments.dropFirst())
    let home = ProcessInfo.processInfo.environment["REHEARSE_HOME"] ?? NSHomeDirectory() + "/.rehearse"
    guard let first = arguments.first, !["help", "--help", "-h"].contains(first) else { print(help); return 0 }
    if first == "--version" { print("rehearse \(version)"); return 0 }
    let store = try Store(home: home)
    guard ["list", "show", "diff", "keep", "discard", "undo"].contains(first) else { return try rehearse(arguments, store: store) }

    arguments.removeFirst()
    func flag(_ name: String) -> Bool {
        guard let index = arguments.firstIndex(of: name) else { return false }
        arguments.remove(at: index)
        return true
    }
    func id() -> String? {
        guard let next = arguments.first, store.sessions().contains(where: { $0.record.id == next }) else { return nil }
        return arguments.removeFirst()
    }
    func finish() {
        guard arguments.isEmpty else { fail("I don't know what \(arguments[0]) means here. See: rehearse help") }
    }

    switch first {
    case "list":
        let json = flag("--json")
        finish()
        let sessions = store.sessions().filter { $0.record.state != .undone }
        if json { for session in sessions { try printJSON(session.record) }; return 0 }
        if sessions.isEmpty { print("No rehearsals yet.") }
        for session in sessions {
            let record = session.record, files = record.changes.filter { !$0.isFolder }.count
            let state = record.state == .pending ? Terminal.paint("waiting", .yellow) : record.state == .kept ? Terminal.paint("kept   ", .green) : Terminal.paint("stopped", .red)
            print("\(Terminal.paint(record.id, .bold))  \(state)  \(count(files, "file"))  \(Report(record: record).commandText)  \(Terminal.paint(short(record.root), .dim))")
        }
    case "show":
        let all = flag("--all"), json = flag("--json")
        let session = try pick(id(), [.pending, .kept, .applying], "show", store: store)
        finish()
        if json { try printJSON(session.record) } else { print(Report(record: session.record).text(all: all)) }
    case "diff":
        let session = try pick(id(), [.pending], "compare", store: store)
        Terminal.page(try diffText(session, only: arguments))
    case "keep":
        let safe = flag("--safe")
        var only: [String] = []
        while let index = arguments.firstIndex(of: "--only") {
            guard index + 1 < arguments.count else { fail("--only needs a file or folder after it.") }
            var path = arguments[index + 1]
            while path.hasSuffix("/") { path.removeLast() }
            only.append(path.hasPrefix("./") ? String(path.dropFirst(2)) : path)
            arguments.removeSubrange(index...index + 1)
        }
        if safe && !only.isEmpty { fail("Use either --safe or --only, not both.") }
        let session = try pick(id(), [.pending], "keep", store: store)
        finish()
        try keep(session, safe ? .safe : only.isEmpty ? .everything : .only(only))
    case "discard":
        let waiting: [Record.State] = [.pending, .running]
        if flag("--all") {
            finish()
            let sessions = store.sessions().filter { $0.record.state == .pending }
            for session in sessions { try session.delete() }
            print("Discarded \(count(sessions.count, "rehearsal")).")
        } else {
            let session = try pick(id(), waiting, "discard", store: store)
            finish()
            try session.delete()
            print("Discarded. Nothing changed.")
        }
    default:
        let session = try pick(id(), [.kept, .applying], "undo", store: store)
        finish()
        try session.undo()
        print("Undone. \(short(session.record.root)) is as it was before.")
    }
    return 0
}

do { exit(try main()) } catch { fail("\(error)", code: 1) }
