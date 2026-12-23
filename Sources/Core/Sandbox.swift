import Foundation

public struct Limits: Codable, Equatable, Sendable {
    public var offline = false
    public var hideSecrets = false
    /// Places outside the folder that the command may really change.
    public var allowed: [String] = []
    public init() {}
}

enum Sandbox {
    static let secretPlaces = [
        ".ssh", ".aws", ".gnupg", ".kube", ".azure", ".docker/config.json", ".config/gh", ".config/gcloud",
        ".netrc", ".npmrc", ".pypirc", ".git-credentials", "Library/Keychains", "Library/Cookies",
        "Library/Application Support/Google/Chrome", "Library/Application Support/Firefox",
        "Library/Application Support/BraveSoftware", "Library/Application Support/Microsoft Edge",
        "Library/Application Support/Arc", "Library/Safari",
    ]

    /// Programs that would make something outside the sandbox act on the command's behalf.
    static let escapes = [
        "/bin/launchctl", "/usr/bin/open", "/usr/bin/crontab", "/usr/bin/at", "/usr/bin/batch",
        "/usr/bin/sudo", "/usr/bin/su", "/usr/bin/login",
    ]

    static func quote(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func profile(writable: [String], limits: Limits, tag: String, userHome: String) -> String {
        let note = "(with message \(quote(tag)))"
        var lines = ["(version 1)", "(allow default)", "(deny file-write* \(note))"]
        lines += (writable + limits.allowed).map { "(allow file-write* (subpath \(quote($0))))" }
        lines += [
            "(allow file-write* (literal \"/dev/null\") (literal \"/dev/zero\") (regex #\"^/dev/(tty|pty|ptmx|fd/)\"))",
            // Every program touches this at launch, so it isn't worth reporting.
            "(deny file-write* (literal \"/dev/dtracehelper\") (with no-log))",
            "(deny user-preference-write \(note))",
            "(deny appleevent-send \(note))",
            "(deny lsopen \(note))",
            "(deny job-creation \(note))",
            "(deny signal \(note))",
            "(allow signal (target same-sandbox))",
            "(deny process-exec \(note) \(escapes.map { "(literal \(quote($0)))" }.joined(separator: " ")))",
            // The sandbox refuses programs that run as root. `ps` only reads, and build tools use it.
            "(allow process-exec (literal \"/bin/ps\") (with no-sandbox))",
        ]
        if limits.offline {
            lines += [
                "(deny network* \(note))",
                "(allow network* (local ip \"localhost:*\"))",
                "(allow network* (remote ip \"localhost:*\"))",
            ]
            lines += writable.map { "(allow network* (subpath \(quote($0))))" }
        } else {
            lines.append("(allow network-outbound (remote ip) (with report) \(note))")
            lines.append("(allow network-outbound (remote ip \"localhost:*\"))")
        }
        lines.append("(deny network-outbound \(note) (regex #\"(docker|podman|containerd)[^/]*\\.sock$\"))")
        if limits.hideSecrets {
            lines += secretPlaces.map { "(deny file-read* \(note) (subpath \(quote(userHome + "/" + $0))))" }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func looksSecret(_ name: String) -> Bool {
        let name = name.uppercased()
        return ["TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIAL", "API_KEY", "APIKEY", "PRIVATE_KEY", "ACCESS_KEY"]
            .contains { name.contains($0) }
    }

    /// The command's environment, pointed at the copy instead of the real folder.
    static func environment(_ base: [String: String], root: String, stage: String, runFolder: String,
                            temporary: String, cache: String, id: String, limits: Limits) -> [String: String] {
        var result = base.mapValues { redirect($0, from: root, to: stage) }
        if limits.hideSecrets { result = result.filter { !looksSecret($0.key) } }
        result["PWD"] = runFolder
        result["OLDPWD"] = nil
        result["TMPDIR"] = temporary + "/"
        result["REHEARSE"] = id
        // Package managers fail if they can't write their caches, so each rehearsal gets its own.
        for (name, folder) in [
            "XDG_CACHE_HOME": "xdg", "npm_config_cache": "npm", "YARN_CACHE_FOLDER": "yarn", "PIP_CACHE_DIR": "pip",
            "UV_CACHE_DIR": "uv", "GOCACHE": "go-build", "GOMODCACHE": "go-mod", "HOMEBREW_CACHE": "homebrew",
            "CLANG_MODULE_CACHE_PATH": "clang", "BUN_INSTALL_CACHE_DIR": "bun",
        ] { result[name] = cache + "/" + folder }
        return result
    }

    /// Swaps `root` for `stage` wherever it appears as a whole path: "/a/app" but not "/a/apple".
    static func redirect(_ text: String, from root: String, to stage: String) -> String {
        guard text.contains(root) else { return text }
        var result = "", rest = Substring(text)
        while let found = rest.range(of: root) {
            let next = found.upperBound < rest.endIndex ? rest[found.upperBound] : "/"
            let whole = !(next.isLetter || next.isNumber || "-_.".contains(next))
            result += rest[..<found.lowerBound] + (whole ? stage : root)
            rest = rest[found.upperBound...]
        }
        return result + rest
    }
}

/// Something the command tried to do beyond its folder.
public struct Attempt: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case write, read, network, program, settings, control }
    public var kind: Kind
    public var target: String
    public var program: String
    public var blocked: Bool

    /// Reads macOS's own log of sandbox decisions, one JSON object per line.
    static func parse(_ log: String, tag: String) -> [Attempt] {
        let pattern = try! NSRegularExpression(pattern: #"Sandbox: (.+?)\(\d+\) (allow|deny)(?:\(\d+\))? (\S+) ?([^\n]*)"#)
        var result: [Attempt] = [], seen = Set<String>()
        for line in log.split(separator: "\n") where line.hasPrefix("{") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let message = object["eventMessage"] as? String, message.contains(tag),
                  let match = pattern.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)) else { continue }
            func group(_ number: Int) -> String { Range(match.range(at: number), in: message).map { String(message[$0]) } ?? "" }
            let operation = group(3)
            let kind: Kind
            if operation.hasPrefix("file-write") { kind = .write }
            else if operation.hasPrefix("file-read") { kind = .read }
            else if operation.hasPrefix("network") || operation.hasPrefix("system-socket") { kind = .network }
            else if operation.hasPrefix("process-exec") { kind = .program }
            else if operation.hasPrefix("user-preference") { kind = .settings }
            else { kind = .control }
            var target = group(4)
            if kind == .control { target = target.isEmpty ? operation : operation + " " + target }
            let attempt = Attempt(kind: kind, target: target, program: group(1), blocked: group(2) == "deny")
            if seen.insert("\(kind)\(attempt.blocked)\(target)").inserted { result.append(attempt) }
        }
        return result
    }
}
