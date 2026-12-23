import Foundation

public struct Change: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable { case added, modified, deleted }

    public var path: String
    public var action: Action
    public var oldKind: Kind?
    public var newKind: Kind?
    public var oldSize: Int64
    public var newSize: Int64
    public var oldMode: UInt16
    public var newMode: UInt16
    /// Only the permissions differ.
    public var modeOnly: Bool

    init(path: String, old: Stamp?, new: Stamp?, modeOnly: Bool = false) {
        self.path = path
        action = old == nil ? .added : new == nil ? .deleted : .modified
        oldKind = old?.kind
        newKind = new?.kind
        oldSize = old?.size ?? 0
        newSize = new?.size ?? 0
        oldMode = old?.mode ?? 0
        newMode = new?.mode ?? 0
        self.modeOnly = modeOnly
    }

    /// The item turned into something else, such as a folder replaced by a symlink.
    var changedKind: Bool { action == .modified && oldKind != newKind }
    public var isFolder: Bool { !changedKind && (newKind ?? oldKind) == .directory }
}

public enum Changes {
    /// Compares the rehearsal copy with how it looked before the command ran.
    static func find(original root: String, baseline: Files.Copy, stage: String, now: Tree) -> [Change] {
        var changes: [Change] = []
        for (path, old) in baseline.original {
            guard let before = baseline.copy[path] else { continue }
            guard let new = now[path] else {
                changes.append(Change(path: path, old: old, new: nil))
                continue
            }
            if new == before { continue }
            if new.kind != old.kind {
                changes.append(Change(path: path, old: old, new: new))
                continue
            }
            let a = root + "/" + path, b = stage + "/" + path
            let same: Bool
            switch new.kind {
            case .directory: same = true
            case .symlink: same = Files.linkTarget(a) == Files.linkTarget(b)
            case .file: same = new.size == old.size && Files.sameContent(a, b)
            }
            if !same {
                changes.append(Change(path: path, old: old, new: new))
            } else if new.mode != before.mode {
                changes.append(Change(path: path, old: old, new: new, modeOnly: true))
            }
        }
        for (path, new) in now where baseline.copy[path] == nil {
            changes.append(Change(path: path, old: nil, new: new))
        }
        return changes.sorted { $0.path < $1.path }
    }
}

/// The smallest piece of a result that can be kept or left out on its own.
public struct Unit: Equatable, Sendable {
    public var name: String
    public var changes: [Int]
}

/// Splits a result into units, and turns a choice of units back into changes.
public struct UnitMap: Sendable {
    public let changes: [Change]
    public let units: [Unit]
    /// Folders that only changed because something inside them did.
    private let carriers: [Int]
    private let leavesBelow: [String: Int]

    /// Folders with more new or deleted files than this count as one unit (node_modules, build).
    static let collapseAbove = 40

    public init(_ changes: [Change]) {
        self.changes = changes
        var parents = Set<String>()
        for change in changes { parents.formUnion(ancestors(of: change.path)) }

        var carriers: [Int] = [], leaves: [Int] = []
        for (index, change) in changes.enumerated() {
            if change.isFolder && parents.contains(change.path) { carriers.append(index) } else { leaves.append(index) }
        }
        var below: [String: Int] = [:]
        for index in leaves { for parent in ancestors(of: changes[index].path) { below[parent, default: 0] += 1 } }

        let swapped = Set(changes.filter(\.changedKind).map(\.path))
        let whole = Set(changes.filter { $0.isFolder && $0.action != .modified }.map(\.path))
        let large = whole.filter { path in
            below[path, default: 0] > Self.collapseAbove && !ancestors(of: path).contains(where: whole.contains)
        }

        var order: [String] = [], members: [String: [Int]] = [:]
        for index in leaves {
            let path = changes[index].path
            let chain = [path] + ancestors(of: path)
            let name: String
            if chain.last == ".git" {
                name = ".git"
            } else {
                name = chain.last(where: { swapped.contains($0) }) ?? chain.last(where: { large.contains($0) }) ?? path
            }
            if members[name] == nil { order.append(name) }
            members[name, default: []].append(index)
        }
        units = order.map { Unit(name: $0, changes: members[$0]!) }
        self.carriers = carriers
        leavesBelow = below
    }

    /// The changes needed to apply just these units, folders included.
    public func select(_ chosen: Set<Int>) -> [Change] {
        let picked = Set(chosen.flatMap { units[$0].changes })
        var pickedBelow: [String: Int] = [:]
        for index in picked { for parent in ancestors(of: changes[index].path) { pickedBelow[parent, default: 0] += 1 } }
        let folders = carriers.filter { index in
            let change = changes[index], count = pickedBelow[change.path, default: 0]
            return change.action == .deleted ? count == leavesBelow[change.path] : count > 0
        }
        return (picked.sorted() + folders).map { changes[$0] }.sorted { $0.path < $1.path }
    }

    /// Units at or below a path the user typed.
    public func units(matching path: String) -> Set<Int> {
        Set(units.indices.filter { units[$0].name == path || units[$0].name.hasPrefix(path + "/") })
    }
}
