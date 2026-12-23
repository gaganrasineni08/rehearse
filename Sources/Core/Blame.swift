import Foundation

/// What running the user's own check, such as their tests, said about a result.
public struct CheckResult: Codable, Equatable, Sendable {
    public var command: String
    public var passedBefore: Bool
    public var passedAfter = false
    /// The changes that have to be left out for the check to pass. Empty if it wasn't needed.
    public var toBlame: [String] = []
    /// How many units are left once those are out. That exact combination passed the check.
    public var safeCount = 0
    /// False if the search ran out of time, so a smaller answer may exist.
    public var searchFinished = true
    public var runs = 0
    public var lastOutput = ""
    public init(command: String, passedBefore: Bool) {
        self.command = command
        self.passedBefore = passedBefore
    }
}

/// Finds the fewest changes to leave out so that a check passes again.
///
/// This is delta debugging (Zeller, 1999), run from the "leave out" side. Asking which
/// changes fail on their own would blame a file merely for needing another new file.
/// Asking what must go keeps everything else in place, and the answer is always a
/// combination that was really run and really passed.
enum Blame {
    struct Answer: Equatable {
        var leaveOut: [Int]
        var finished: Bool
    }

    /// `passes` gets the units to leave out. Leaving out all of them must be known to pass.
    static func search(count: Int, passes: (Set<Int>) throws -> Bool?) rethrows -> Answer {
        var suspects = Array(0..<count)
        var pieces = 2
        var known: [Set<Int>: Bool] = [:]
        func test(_ candidate: [Int]) throws -> Bool? {
            let key = Set(candidate)
            if let answer = known[key] { return answer }
            guard let answer = try passes(key) else { return nil }
            known[key] = answer
            return answer
        }
        search: while suspects.count > 1 {
            let size = Double(suspects.count) / Double(pieces)
            let parts = (0..<pieces).map { Array(suspects[Int(Double($0) * size)..<Int(Double($0 + 1) * size)]) }
            for part in parts {
                guard let passed = try test(part) else { return Answer(leaveOut: suspects, finished: false) }
                if passed {
                    suspects = part
                    pieces = 2
                    continue search
                }
            }
            if pieces > 2 {
                for part in parts {
                    let rest = suspects.filter { !part.contains($0) }
                    guard let passed = try test(rest) else { return Answer(leaveOut: suspects, finished: false) }
                    if passed {
                        suspects = rest
                        pieces -= 1
                        continue search
                    }
                }
            }
            if pieces >= suspects.count { break }
            pieces = min(suspects.count, pieces * 2)
        }
        return Answer(leaveOut: suspects, finished: true)
    }
}
