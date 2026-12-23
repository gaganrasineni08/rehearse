import Darwin
import Foundation

enum Style: String { case bold = "1", dim = "2", red = "31", green = "32", yellow = "33", cyan = "36" }

enum Terminal {
    static let isInteractive = isatty(STDOUT_FILENO) == 1
    static let hasColor: Bool = {
        let environment = ProcessInfo.processInfo.environment
        if environment["CLICOLOR_FORCE"].map({ $0 != "0" }) ?? false { return true }
        return isInteractive && environment["NO_COLOR"] == nil && environment["TERM"] != "dumb"
    }()

    static func paint(_ text: String, _ styles: Style...) -> String {
        hasColor ? "\u{1B}[" + styles.map(\.rawValue).joined(separator: ";") + "m" + text + "\u{1B}[0m" : text
    }

    /// File names and contents come from the command, so they mustn't be able to control the terminal.
    static func clean(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isControl) else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.map { isControl($0) ? "\u{FFFD}" : $0 }))
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value < 0x20 && scalar != "\t") || (0x7F...0x9F).contains(scalar.value)
            || (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    }

    static func complain(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

    /// A line that replaces itself, for work that takes a moment.
    static func progress(_ text: String) {
        guard isatty(STDERR_FILENO) == 1 else { return }
        FileHandle.standardError.write(Data(("\r\u{1B}[K" + (text.isEmpty ? "" : paint(text + "…", .dim))).utf8))
    }

    /// Waits for one key. Reads the terminal itself, so it works after `curl … | rehearse sh`.
    static func readKey() -> Character? {
        let terminal = open("/dev/tty", O_RDWR)
        guard terminal >= 0 else { return nil }
        defer { close(terminal) }
        var saved = termios()
        guard tcgetattr(terminal, &saved) == 0 else { return nil }
        var raw = saved
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        tcsetattr(terminal, TCSAFLUSH, &raw)
        defer { tcsetattr(terminal, TCSAFLUSH, &saved) }
        var byte: UInt8 = 0
        guard read(terminal, &byte, 1) == 1, byte != 3, byte != 4 else { return nil }
        return Character(Unicode.Scalar(byte))
    }

    /// Shows long text in `less`. Started directly, not with `Process`, which would put it in
    /// the background, where it isn't allowed to use the terminal.
    static func page(_ text: String) {
        let file = NSTemporaryDirectory() + "rehearse-\(UUID().uuidString).diff"
        defer { unlink(file) }
        guard isInteractive, (try? Data(text.utf8).write(to: URL(fileURLWithPath: file))) != nil,
              let pager = try? Runner.start(["/usr/bin/less", "-FRX", file],
                                            .init(environment: ProcessInfo.processInfo.environment)) else {
            print(text, terminator: "")
            return
        }
        _ = Runner.wait(pager)
    }
}
