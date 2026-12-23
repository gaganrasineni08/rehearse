import Foundation

func count(_ number: Int, _ one: String, _ many: String? = nil) -> String {
    "\(number) \(number == 1 ? one : many ?? one + "s")"
}

/// Shortens the home folder to "~".
func short(_ path: String) -> String {
    let home = NSHomeDirectory()
    return Terminal.clean(path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path)
}

func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

func duration(_ seconds: Double) -> String {
    seconds < 60 ? String(format: "%.1fs", seconds) : "\(Int(seconds) / 60)m \(Int(seconds) % 60)s"
}

struct Report {
    let record: Record

    var commandText: String {
        let parts = record.command.count == 3 && record.command[0] == "/bin/sh" && record.command[1] == "-c"
            ? [record.command[2]] : record.command.map { $0.contains(" ") || $0.isEmpty ? "'\($0)'" : $0 }
        return Terminal.clean(parts.joined(separator: " ").replacingOccurrences(of: "\n", with: " "))
    }

    private struct Row {
        var action: Change.Action
        var name: String
        var detail: String
    }

    /// One line per change, with whole new or deleted folders on a single line.
    private var rows: [Row] {
        let whole = Set(record.changes.filter { $0.isFolder && $0.action != .modified }.map(\.path))
        var rows: [Row] = [], folders: [String: (action: Change.Action, files: Int, bytes: Int64)] = [:], order: [String] = []
        var git = 0
        for change in record.changes {
            if change.path == ".git" || change.path.hasPrefix(".git/") {
                if !change.isFolder { git += 1 }
                continue
            }
            var top: String?
            var path = change.path
            if whole.contains(path) { top = path }
            while let slash = path.lastIndex(of: "/") {
                path = String(path[..<slash])
                if whole.contains(path) { top = path }
            }
            if let top {
                if folders[top] == nil { order.append(top); folders[top] = (change.action, 0, 0) }
                if !change.isFolder {
                    folders[top]!.files += 1
                    folders[top]!.bytes += change.action == .deleted ? change.oldSize : change.newSize
                }
            } else {
                let detail: String
                if change.modeOnly { detail = "permissions" }
                else if change.action == .modified, change.oldKind != change.newKind { detail = "now a \(change.newKind == .symlink ? "link" : change.newKind == .directory ? "folder" : "file")" }
                else if change.action == .modified { detail = "\(size(change.oldSize)) → \(size(change.newSize))" }
                else { detail = size(change.action == .deleted ? change.oldSize : change.newSize) }
                rows.append(Row(action: change.action, name: change.path, detail: detail))
            }
        }
        for name in order {
            let folder = folders[name]!
            rows.append(Row(action: folder.action, name: name + "/",
                            detail: folder.files == 0 ? "empty folder" : "\(count(folder.files, "file")), \(size(folder.bytes))"))
        }
        rows.sort { $0.name < $1.name }
        if git > 0 { rows.append(Row(action: .modified, name: ".git/", detail: "\(count(git, "file")) of git's own data")) }
        return rows
    }

    private func symbol(_ action: Change.Action) -> (String, Style) {
        switch action {
        case .added: return ("+", .green)
        case .modified: return ("~", .yellow)
        case .deleted: return ("-", .red)
        }
    }

    func text(all: Bool) -> String {
        var lines: [String] = []
        func heading(_ text: String) { lines += ["", "  " + Terminal.paint(text, .bold)] }

        let outcome = record.exitCode == 0 ? "" : ", " + Terminal.paint(
            record.exitCode == 130 ? "stopped" : "failed with code \(record.exitCode)", .red)
        lines.append("")
        lines.append("  " + Terminal.paint("Rehearsed", .bold, .cyan) + "  \(commandText)  " + Terminal.paint("\(duration(record.seconds))", .dim) + outcome)
        switch record.state {
        case .kept: lines.append(Terminal.paint("  Kept in \(short(record.root))", .dim))
        case .undone: lines.append(Terminal.paint("  Undone in \(short(record.root))", .dim))
        default: lines.append(Terminal.paint("  Nothing in \(short(record.root)) has changed yet.", .dim))
        }

        if record.changes.isEmpty {
            heading("No files would change")
        } else {
            let files = record.changes.filter { !$0.isFolder }
            func total(_ action: Change.Action) -> Int { files.filter { $0.action == action }.count }
            let totals = [(Change.Action.added, "added"), (.modified, "changed"), (.deleted, "deleted")].compactMap { action, word in
                total(action) == 0 ? nil : Terminal.paint("\(total(action)) \(word)", symbol(action).1, .bold)
            }
            lines += ["", "  " + (totals.isEmpty ? "Only folders" : totals.joined(separator: "  "))]
            let rows = rows, shown = all ? rows : Array(rows.prefix(20))
            let width = min(56, shown.map { $0.name.count }.max() ?? 0)
            for row in shown {
                let (mark, style) = symbol(row.action)
                let name = Terminal.clean(row.name)
                lines.append("  " + Terminal.paint(mark + " " + name, style) + String(repeating: " ", count: max(2, width - name.count + 2))
                    + Terminal.paint(row.detail, .dim))
            }
            if shown.count < rows.count {
                lines.append(Terminal.paint("  … \(rows.count - shown.count) more: rehearse show \(record.id) --all", .dim))
            }
        }

        if !record.notices.isEmpty {
            heading("Before you keep it")
            for notice in record.notices {
                let mark = notice.level == .danger ? Terminal.paint("!", .red, .bold) : notice.level == .warning ? Terminal.paint("!", .yellow, .bold) : "·"
                lines.append("  \(mark) \(notice.text)")
                lines += some(notice.paths.map(Terminal.clean), all)
            }
        }

        lines += attempts(all)
        lines += check()
        return lines.joined(separator: "\n") + "\n"
    }

    private func some(_ items: [String], _ all: Bool, limit: Int = 4) -> [String] {
        let shown = all ? items[...] : items.prefix(limit)
        return shown.map { Terminal.paint("      " + $0, .dim) }
            + (shown.count < items.count ? [Terminal.paint("      and \(items.count - shown.count) more", .dim)] : [])
    }

    private func attempts(_ all: Bool) -> [String] {
        guard let attempts = record.attempts else {
            return ["", Terminal.paint("  Outside this folder: writes were blocked, but macOS's log couldn't be read, so they aren't listed.", .dim)]
        }
        var lines: [String] = []
        let groups: [(Attempt.Kind, String)] = [
            (.write, "Tried to write"), (.read, "Tried to read secrets"), (.program, "Tried to start"),
            (.settings, "Tried to change settings for"), (.control, "Tried to control other apps or processes"), (.network, "Tried to go online"),
        ]
        for (kind, title) in groups {
            let items = attempts.filter { $0.kind == kind && $0.blocked }
            guard !items.isEmpty else { continue }
            lines.append("  " + Terminal.paint("×", .red, .bold) + " \(title)")
            lines += some(items.map {
                let target = $0.target.hasSuffix("/mDNSResponder") ? "looking up an internet address" : short($0.target)
                return "\(target)  (\(Terminal.clean($0.program)))"
            }, all)
        }
        if !lines.isEmpty { lines.insert("  " + Terminal.paint("Blocked outside this folder", .bold), at: 0); lines.insert("", at: 0) }
        let online = attempts.filter { $0.kind == .network && !$0.blocked }
        if !online.isEmpty {
            let programs = Array(Set(online.map { Terminal.clean($0.program) })).sorted().joined(separator: ", ")
            lines += ["", "  " + Terminal.paint("Went online for real", .bold) + Terminal.paint("  \(programs): anything it sent can't be undone", .dim)]
        }
        return lines
    }

    private func check() -> [String] {
        guard let check = record.check else { return [] }
        var lines = ["", "  " + Terminal.paint("Check", .bold) + "  \(Terminal.clean(check.command))"]
        switch (check.passedBefore, check.passedAfter) {
        case (true, true): lines.append("  " + Terminal.paint("✓ Still passes", .green))
        case (false, true): lines.append("  " + Terminal.paint("✓ Failed before, passes now", .green))
        case (false, false): lines.append("  " + Terminal.paint("✗ Failed before the command ran too, so it can't show what this changed", .yellow))
        case (true, false):
            lines.append("  " + Terminal.paint("✗ Passed before, fails now", .red, .bold))
            if !check.toBlame.isEmpty {
                lines.append("  " + (check.searchFinished ? "Broken by" : "Narrowed down to") + Terminal.paint("  (\(count(check.runs - 2, "combination")) tried)", .dim))
                lines += check.toBlame.prefix(8).map { "      " + Terminal.paint(Terminal.clean($0), .red, .bold) }
                if check.toBlame.count > 8 { lines.append("      and \(check.toBlame.count - 8) more") }
                if check.safeCount > 0 {
                    lines.append("  " + Terminal.paint("✓ Without \(check.toBlame.count == 1 ? "it" : "them"), the other \(count(check.safeCount, "change")) \(check.safeCount == 1 ? "passes" : "pass")", .green))
                }
            }
            let output = check.lastOutput.split(separator: "\n").suffix(5).map { Terminal.clean(String($0)) }
            if check.toBlame.isEmpty || check.safeCount == 0, !output.isEmpty { lines += output.map { Terminal.paint("      │ " + $0, .dim) } }
        }
        return lines
    }
}

/// A line-by-line diff of the result against the real folder.
func diffText(_ session: Session, only paths: [String]) throws -> String {
    let record = session.record
    var text = ""
    for change in record.changes where !change.isFolder {
        if !paths.isEmpty, !paths.contains(where: { change.path == $0 || change.path.hasPrefix($0 + "/") }) { continue }
        if paths.isEmpty, change.path.hasPrefix(".git/") { continue }
        let name = Terminal.clean(change.path)
        if change.modeOnly {
            text += Terminal.paint("\(name): permissions \(String(change.oldMode, radix: 8)) → \(String(change.newMode, radix: 8))", .bold) + "\n"
            continue
        }
        guard change.oldKind != .symlink, change.newKind != .symlink, change.oldKind != .directory, change.newKind != .directory else {
            text += Terminal.paint("\(name): \(change.action.rawValue) link or folder", .bold) + "\n"
            continue
        }
        let old = change.action == .added ? "/dev/null" : record.root + "/" + change.path
        let new = change.action == .deleted ? "/dev/null" : session.stage + "/" + change.path
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/diff")
        process.arguments = ["-u", "-L", change.action == .added ? "/dev/null" : "before/\(name)",
                             "-L", change.action == .deleted ? "/dev/null" : "after/\(name)", "--", old, new]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).dropLast() {
            let line = Terminal.clean(line.replacingOccurrences(of: session.stage, with: record.root))
            if line.hasPrefix("---") || line.hasPrefix("+++") || line.hasPrefix("Binary files") { text += Terminal.paint(line, .bold) }
            else if line.hasPrefix("@@") { text += Terminal.paint(line, .cyan) }
            else if line.hasPrefix("+") { text += Terminal.paint(line, .green) }
            else if line.hasPrefix("-") { text += Terminal.paint(line, .red) }
            else { text += line }
            text += "\n"
        }
    }
    return text.isEmpty ? "Nothing to compare.\n" : text
}
