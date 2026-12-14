import Foundation

public enum EntryKind: UInt8, Sendable {
    case file, symlink, other
}

/// One non-directory entry. Kept as a struct so millions of them stay cheap.
public struct FileEntry: Sendable {
    public var name: String
    public var kind: EntryKind
    /// Logical length (what Finder "Size" shows).
    public var logicalSize: Int64
    /// Allocated bytes for this path. Naive tools sum this per path.
    public var allocSize: Int64
    /// APFS: bytes not trapped in a clone or snapshot, i.e. freed immediately on delete.
    /// -1 when the volume does not report it.
    public var privateSize: Int64
    public var fileID: UInt64
    public var linkCount: UInt32
    public var cloneID: UInt64
    public var cloneRefCount: UInt32
    public var extFlags: UInt64

    /// Filled by `Aggregator`: bytes freed by deleting only this path.
    public var reclaimable: Int64 = 0
    /// Filled by `Aggregator`: hard links to this inode that live outside the scanned tree.
    public var linksOutsideScan: UInt32 = 0

    public var mayShareBlocks: Bool { extFlags & 0x1 != 0 }
    public var isHardLinked: Bool { kind == .file && linkCount > 1 }
    /// Pure clone sharing its whole data stream with other files.
    public var isCloneGroupMember: Bool { kind == .file && mayShareBlocks && cloneRefCount > 1 && cloneID != 0 }
    /// Bytes this path shares with clones or snapshots.
    public var sharedBytes: Int64 { privateSize >= 0 ? max(0, allocSize - privateSize) : 0 }
    /// What deleting the inode frees when nothing else references it.
    public var exclusiveBytes: Int64 { privateSize >= 0 ? min(privateSize, allocSize) : allocSize }
}

/// Files below the scanner's keep threshold, folded into one total per directory.
public struct SmallFiles: Sendable {
    // 32-bit counts keep `DirNode` in a smaller allocation class; one folder never holds 2^31 files.
    private var count32: Int32 = 0
    private var sharedCount32: Int32 = 0
    public var count: Int {
        get { Int(count32) }
        set { count32 = Int32(clamping: newValue) }
    }
    /// Of `count`, files that are hard-linked or APFS clones.
    public var sharedCount: Int {
        get { Int(sharedCount32) }
        set { sharedCount32 = Int32(clamping: newValue) }
    }
    public var allocSize: Int64 = 0
    public var logicalSize: Int64 = 0
    /// Bytes these files free on their own (shared data is credited via `GroupTable`).
    public var exclusive: Int64 = 0
}

/// A whole volume holds over 14 million of these, so every stored field counts: the layout is
/// kept at 192 bytes (`DirNodeLayoutTests`). Sizes the node can derive are computed instead.
public final class DirNode: @unchecked Sendable {
    public let name: String
    /// The tree owns children strongly and callers keep the root alive, so the back pointer
    /// skips the per-object side table a `weak` reference would allocate.
    public private(set) unowned(unsafe) var parent: DirNode?

    public internal(set) var dirs: [DirNode] = []
    public internal(set) var files: [FileEntry] = []
    public internal(set) var small = SmallFiles()
    /// errno when the directory could not be read, 0 otherwise.
    public internal(set) var readError: Int32 = 0
    /// Folders below (and including) this one not read yet. 0 once this subtree is fully scanned.
    private var pendingDirs32: Int32 = 0
    /// Depth below the root; past `UInt16.max` it is counted from the parent chain.
    private let storedDepth: UInt16
    /// Set when the directory sits on another volume and was not descended into.
    public internal(set) var isMountPoint = false
    /// Set when the directory left the tree, so stale group pointers to it are recognised.
    public internal(set) var isDetached = false

    public var depth: Int {
        if storedDepth < UInt16.max { return Int(storedDepth) }
        var n = 0
        var ancestor = parent
        while let a = ancestor {
            n += 1
            ancestor = a.parent
        }
        return n
    }

    /// Sums over this subtree, filled by `Aggregator` and kept current by `LiveTree`.
    var totals = Totals()

    /// Sum of allocated bytes over every path below, counting each hard link and clone in full.
    public var reportedSize: Int64 { totals.reported }
    /// Bytes the volume gets back when this whole directory is deleted.
    public var reclaimableSize: Int64 { totals.reclaimable }
    public var logicalSize: Int64 { totals.logical }
    public var itemCount: Int { totals.items }
    /// Reported bytes held by hard links whose other links are outside this directory.
    public var hardLinkSharedSize: Int64 { max(0, totals.hardLinkAlloc - totals.hardLinkCredit) }
    /// Reported bytes shared with clones/snapshots outside this directory.
    public var cloneSharedSize: Int64 { max(0, sharedSize - hardLinkSharedSize) }

    public internal(set) var pendingDirs: Int {
        get { Int(pendingDirs32) }
        set { pendingDirs32 = Int32(clamping: newValue) }
    }
    public var isScanning: Bool { pendingDirs > 0 }

    // This directory's own entries, before roll-up.
    var ownReported: Int64 { files.reduce(small.allocSize) { $0 + $1.allocSize } }
    var ownLogical: Int64 { files.reduce(small.logicalSize) { $0 + $1.logicalSize } }
    var ownItems: Int { small.count + files.count }
    /// Bytes this directory's own unshared files free.
    var ownCredit: Int64 = 0
    var ownHardLinkAlloc: Int64 = 0
    /// Shared data credited here because every member of its group is below; set by `GroupTable.settle`.
    var groupCredit: Int64 = 0
    /// Of `groupCredit`, the allocated size of hard-linked inodes, for the hard-link breakdown.
    var hardLinkCredit: Int64 = 0
    /// Hard-link and clone groups this directory's own files belong to, one key per file.
    var groupKeys: [GroupKey] = []

    /// Set on the root: every hard-link and clone group in the tree, kept for live updates.
    /// Held beside the tree rather than in it, so other nodes do not pay for the field.
    var groups: GroupTable? {
        get { RootGroups.get(self) }
        set { RootGroups.set(self, newValue) }
    }

    deinit {
        // Only roots have depth 0. Reading `parent` here would retain it, and a node can
        // outlive its parent (a deleted folder's child still held by a row).
        if storedDepth == 0 { RootGroups.set(self, nil) }
    }

    /// This directory's own contribution to its subtree sums.
    var own: Totals {
        Totals(reported: ownReported, reclaimable: ownCredit + groupCredit, logical: ownLogical,
               items: ownItems + dirs.count, hardLinkAlloc: ownHardLinkAlloc, hardLinkCredit: hardLinkCredit)
    }

    public init(name: String, parent: DirNode?) {
        self.name = name
        self.parent = parent
        self.storedDepth = parent.map { $0.storedDepth == .max ? .max : $0.storedDepth + 1 } ?? 0
    }

    public var path: String {
        guard let parent else { return name }
        let base = parent.path
        return base.hasSuffix("/") ? base + name : base + "/" + name
    }

    public var sharedSize: Int64 { max(0, reportedSize - reclaimableSize) }

    /// Known regenerable folders worth a badge.
    public var cleanupHint: String? {
        switch name {
        case "node_modules": return "deps"
        case ".pnpm-store", ".bun", ".yarn", ".npm": return "pkg cache"
        case ".next", ".nuxt", ".turbo", ".parcel-cache", ".svelte-kit", ".vite": return "build cache"
        case "DerivedData", ".gradle", "Pods", "target", "__pycache__", ".venv", "venv", ".tox", ".mypy_cache", ".pytest_cache":
            return "build"
        default: return nil
        }
    }

    func detachChild(_ child: DirNode) {
        dirs.removeAll { $0 === child }
    }

    /// Removes a named file; returns it so its group membership can be dropped.
    func removeFile(named name: String) -> FileEntry? {
        guard let i = files.firstIndex(where: { $0.name == name }) else { return nil }
        let f = files.remove(at: i)
        ownCredit -= f.reclaimable
        if f.isHardLinked { ownHardLinkAlloc -= f.allocSize }
        return f
    }

    /// Moves a directory scanned under a stand-in node to this node (same name and depth).
    func adopt(_ child: DirNode) {
        child.parent = self
    }

    /// Recomputes `totals` from `own` and the children's totals.
    func retotal() {
        var t = own
        for c in dirs { t += c.totals }
        totals = t
    }
}

/// Group tables of root nodes, which are few.
private enum RootGroups {
    nonisolated(unsafe) static var tables: [ObjectIdentifier: GroupTable] = [:]
    static let lock = NSLock()

    static func get(_ root: DirNode) -> GroupTable? {
        lock.lock(); defer { lock.unlock() }
        return tables[ObjectIdentifier(root)]
    }

    static func set(_ root: DirNode, _ table: GroupTable?) {
        lock.lock(); defer { lock.unlock() }
        tables[ObjectIdentifier(root)] = table
    }
}

/// Subtree sums. Every field is a plain sum, so a change anywhere moves the ancestors' sums by
/// the same amount.
struct Totals: Equatable {
    var reported: Int64 = 0
    var reclaimable: Int64 = 0
    var logical: Int64 = 0
    var items = 0
    var hardLinkAlloc: Int64 = 0
    var hardLinkCredit: Int64 = 0

    static func += (a: inout Totals, b: Totals) {
        a.reported += b.reported
        a.reclaimable += b.reclaimable
        a.logical += b.logical
        a.items += b.items
        a.hardLinkAlloc += b.hardLinkAlloc
        a.hardLinkCredit += b.hardLinkCredit
    }
}

/// A hard-linked inode (file id) or an APFS clone group (clone id, tagged with the top bit).
struct GroupKey: Hashable {
    let raw: UInt64
    static func inode(_ id: UInt64) -> GroupKey { GroupKey(raw: id & ~(1 << 63)) }
    static func clone(_ id: UInt64) -> GroupKey { GroupKey(raw: id | (1 << 63)) }
    var isClone: Bool { raw & (1 << 63) != 0 }
    var id: UInt64 { raw & ~(1 << 63) }
}

public enum ScanItem {
    case dir(DirNode)
    case file(FileEntry, parent: DirNode)
    /// Every file in the directory below the keep threshold, shown as one row.
    case smallFiles(DirNode)

    public var name: String {
        switch self {
        case .dir(let d): return d.name
        case .file(let f, _): return f.name
        case .smallFiles(let d): return "\(d.smallFileCount.formatted()) small files"
        }
    }
    public var reported: Int64 {
        switch self {
        case .dir(let d): return d.reportedSize
        case .file(let f, _): return f.allocSize
        case .smallFiles(let d): return d.smallFilesReported
        }
    }
    public var reclaimable: Int64 {
        switch self {
        case .dir(let d): return d.reclaimableSize
        case .file(let f, _): return f.reclaimable
        case .smallFiles(let d): return d.small.exclusive
        }
    }
    public var path: String {
        switch self {
        case .dir(let d), .smallFiles(let d): return d.path
        case .file(let f, let p): return (p.path as NSString).appendingPathComponent(f.name)
        }
    }
    public var isDeletable: Bool {
        switch self {
        case .dir(let d): return d.parent != nil
        case .file: return true
        case .smallFiles: return false
        }
    }
}

extension DirNode {
    public var smallFileCount: Int { small.count }
    public var sharedSmallFileCount: Int { small.sharedCount }
    public var smallFilesReported: Int64 { small.allocSize }
}

extension DirNode {
    /// Finds the entry at an absolute path below this root. Small files folded into a
    /// directory's totals have no entry and return nil.
    public func item(atPath target: String) -> ScanItem? {
        let base = path
        guard target.hasPrefix(base + "/") else { return nil }
        let parts = target.dropFirst(base.count + 1).split(separator: "/").map(String.init)
        var d = self
        for (i, part) in parts.enumerated() {
            if let next = d.dirs.first(where: { $0.name == part }) {
                if i == parts.count - 1 { return .dir(next) }
                d = next
            } else if i == parts.count - 1, let f = d.files.first(where: { $0.name == part }) {
                return .file(f, parent: d)
            } else {
                return nil
            }
        }
        return nil
    }

    /// Folders below that look like Hugging Face hub caches.
    public func huggingFaceHubs() -> [DirNode] {
        var out: [DirNode] = []
        var stack = [self]
        while let d = stack.popLast() {
            if d.dirs.contains(where: { $0.name.hasPrefix("models--") || $0.name.hasPrefix("datasets--") || $0.name.hasPrefix("spaces--") }) {
                out.append(d)
            } else {
                stack.append(contentsOf: d.dirs)
            }
        }
        return out
    }
}

/// How a path inside a recognised cache (Hugging Face, bun, npm, uv) is shown and deleted.
public struct PathAnnotation: Sendable {
    public var title: String
    public var subtitle: String
    /// Replaces the tree's sizes, e.g. a model folder that only holds symlinks.
    public var reported: Int64?
    public var real: Int64?
    /// Files outside the item to delete with it.
    public var extraDeletes: [String] = []
    /// Bookkeeping files to rewrite after the delete: file → newline-separated line prefixes to drop.
    public var refsCleanup: [String: String] = [:]
    public var warning = false
    /// Short tag next to the name; the app picks one per cache kind when nil.
    public var badge: String?

    public init(title: String, subtitle: String, reported: Int64? = nil, real: Int64? = nil,
                extraDeletes: [String] = [], refsCleanup: [String: String] = [:], warning: Bool = false) {
        self.title = title
        self.subtitle = subtitle
        self.reported = reported
        self.real = real
        self.extraDeletes = extraDeletes
        self.refsCleanup = refsCleanup
        self.warning = warning
    }
}
