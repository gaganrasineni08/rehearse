import Darwin
import Foundation

/// Set by Ctrl-C. The command being rehearsed gets the signal too.
public nonisolated(unsafe) var wasInterrupted = false

enum Runner {
    struct Options {
        var folder: String?
        var environment: [String: String]
        /// Sends output here instead of the terminal.
        var output: String?
        var ownGroup = false
    }

    static func start(_ arguments: [String], _ options: Options) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if let folder = options.folder { posix_spawn_file_actions_addchdir_np(&actions, folder) }
        if let output = options.output {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_addopen(&actions, 1, output, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
            posix_spawn_file_actions_adddup2(&actions, 1, 2)
        }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGINT, SIGQUIT, SIGPIPE] { sigaddset(&defaults, signal) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var flags = POSIX_SPAWN_SETSIGDEF
        if options.ownGroup {
            flags |= POSIX_SPAWN_SETPGROUP
            posix_spawnattr_setpgroup(&attributes, 0)
        }
        posix_spawnattr_setflags(&attributes, Int16(flags))

        var argv = arguments.map { strdup($0) } + [nil]
        var envp = options.environment.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer { for item in argv + envp { free(item) } }
        var pid: pid_t = 0
        let code = posix_spawn(&pid, arguments[0], &actions, &attributes, &argv, &envp)
        guard code == 0 else { throw RehearseError("Couldn't start \(arguments[0]): \(String(cString: strerror(code)))") }
        return pid
    }

    /// Waits for the exit code. A program ended by a signal gives 128 plus the signal, like a shell.
    static func wait(_ pid: pid_t, timeout: TimeInterval? = nil) -> (code: Int32, timedOut: Bool) {
        var status: Int32 = 0
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        var timedOut = false
        while true {
            let result = waitpid(pid, &status, deadline == nil ? 0 : WNOHANG)
            if result == pid { break }
            if result < 0 && errno != EINTR { return (127, timedOut) }
            if let deadline, !timedOut, wasInterrupted || Date() > deadline {
                timedOut = true
                kill(-pid, SIGKILL)
            }
            if deadline != nil { usleep(10_000) }
        }
        let signal = status & 0x7f
        return (signal == 0 ? (status >> 8) & 0xff : 128 + signal, timedOut)
    }
}

/// Follows macOS's log while a command runs, to learn what the sandbox blocked.
final class SandboxLog {
    private let tag: String
    private let file: String
    private var pid: pid_t = 0

    init(tag: String, file: String) {
        self.tag = tag
        self.file = file
        pid = (try? Runner.start(
            ["/usr/bin/log", "stream", "--style", "ndjson", "--predicate", "eventMessage CONTAINS \"\(tag)\""],
            .init(environment: ProcessInfo.processInfo.environment, output: file, ownGroup: true))) ?? 0
        // It prints a heading once it's listening.
        _ = waitUntil(2) { !self.contents.isEmpty }
    }

    private var contents: String { (try? String(contentsOfFile: file, encoding: .utf8)) ?? "" }

    private func waitUntil(_ seconds: TimeInterval, _ done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if done() { return true }
            usleep(20_000)
        }
        return done()
    }

    /// Stops listening. Nil means the log couldn't be read, which isn't the same as nothing blocked.
    func finish() -> [Attempt]? {
        guard pid > 0 else { return nil }
        // Trip the sandbox on purpose: once that shows up, everything before it has too.
        let marker = "/rehearse-end-of-log"
        let profile = "(version 1)(allow default)(deny file-write* (literal \"\(marker)\") (with message \"\(tag)\"))"
        if let probe = try? Runner.start(["/usr/bin/sandbox-exec", "-p", profile, "/usr/bin/touch", marker],
                                         .init(environment: [:], output: "/dev/null")) { _ = Runner.wait(probe) }
        // JSON may write "/" as "\/", so look for the name alone.
        let complete = waitUntil(3) { self.contents.contains("rehearse-end-of-log") }
        kill(pid, SIGTERM)
        _ = Runner.wait(pid)
        guard complete else { return nil }
        return Attempt.parse(contents, tag: tag).filter { $0.target != marker }
    }
}
