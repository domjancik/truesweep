import Darwin
import Foundation

// Attribute bits from <sys/attr.h>, typed once so the parser stays readable.
private let kCmnName: UInt32 = 0x0000_0001
private let kCmnDevID: UInt32 = 0x0000_0002
private let kCmnObjType: UInt32 = 0x0000_0008
private let kCmnFileID: UInt32 = 0x0200_0000
private let kCmnError: UInt32 = 0x2000_0000
private let kCmnReturnedAttrs: UInt32 = 0x8000_0000
private let kFileLinkCount: UInt32 = 0x0000_0001
private let kFileTotalSize: UInt32 = 0x0000_0002
private let kFileAllocSize: UInt32 = 0x0000_0004
private let kExtPrivateSize: UInt32 = 0x0000_0008
private let kExtCloneID: UInt32 = 0x0000_0100
private let kExtFlags: UInt32 = 0x0000_0200
private let kExtCloneRefCnt: UInt32 = 0x0000_1000
private let kOptCmnExtended: UInt64 = 0x0000_0020

private let kTypeReg: UInt32 = 1
private let kTypeDir: UInt32 = 2
private let kTypeLnk: UInt32 = 5

public struct ScanProgress: Sendable {
    public var files: Int
    public var dirs: Int
    public var reportedBytes: Int64
    public var errors: Int
    public var currentPath: String
    public var finished: Bool
}

/// One directory's contents, built off-lock and published to the tree under the lock.
private struct Listing {
    var dirs: [DirNode] = []
    var children: [(DirNode, String)] = []
    var files: [FileEntry] = []
    var small = SmallFiles()
    var bytes: Int64 = 0
    var logical: Int64 = 0
    var credit: Int64 = 0
    var hardLinkAlloc: Int64 = 0
    var groupKeys: [GroupKey] = []
    var error: Int32 = 0
}

/// Parallel directory walker built on getattrlistbulk(2).
/// Never follows symlinks and never crosses onto another volume.
///
/// The tree is browsable while the scan runs: sizes roll up to every ancestor as each
/// directory finishes, and readers take `withLock` to see a consistent state. Work is spread
/// round-robin over the root's subfolders, so each one gets a rough size early.
public final class DiskScanner: @unchecked Sendable {
    public let rootPath: String
    /// Grows while `run()` executes. Read it only inside `withLock` until the scan finishes.
    public let root: DirNode
    private let threadCount: Int
    private let keepFilesAbove: Int64

    private let lock = NSCondition()
    /// One stack per subtree of the root; `active` lists the non-empty ones in rotation order.
    private var lanes: [[(DirNode, String)]] = []
    private var active: [Int] = []
    private var cursor = 0
    private var busy = 0
    private var cancelled = false
    private var progress = ScanProgress(files: 0, dirs: 0, reportedBytes: 0, errors: 0, currentPath: "", finished: false)
    private var rootDev: Int32 = 0
    let groups: GroupTable
    /// Clone paths a scan lists by folder, so branches can be refreshed later. Each costs about
    /// 16 bytes; a whole volume can hold 90 million.
    public static let defaultMemberLimit = 4_000_000
    /// Branch scans only: subfolders of the root that keep their existing nodes and are not read.
    private let skipChildren: Set<String>

    /// - Parameter keepFilesAbove: files smaller than this are folded into per-directory totals
    ///   (shared ones keep an unnamed record). 0 keeps every file as a named entry.
    /// - Parameter memberLimit: clone paths listed by folder; past it the tree stays exact for
    ///   this scan but cannot be refreshed by branch (`canRefreshBranches`).
    public init(rootPath: String, threads: Int = 6, keepFilesAbove: Int64 = 1_000_000,
                memberLimit: Int = DiskScanner.defaultMemberLimit) {
        self.keepFilesAbove = keepFilesAbove
        self.groups = GroupTable(memberLimit: memberLimit)
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        if realpath(rootPath, &resolved) != nil {
            self.rootPath = String(cString: resolved)
        } else {
            self.rootPath = rootPath
        }
        self.threadCount = max(1, min(threads, 32))
        self.skipChildren = []
        self.root = DirNode(name: self.rootPath, parent: nil)
        root.groups = groups
        root.pendingDirs = 1
    }

    /// Scans the folder `target` stands for into a detached stand-in node with the same name and
    /// parent, for `LiveTree` to merge. Subfolders named in `skipChildren` are listed but not read.
    init(branch target: DirNode, path: String, skipChildren: Set<String>, keepFilesAbove: Int64, threads: Int) {
        self.keepFilesAbove = keepFilesAbove
        self.rootPath = path
        self.threadCount = max(1, min(threads, 32))
        self.skipChildren = skipChildren
        self.groups = GroupTable()
        self.root = DirNode(name: target.name, parent: target.parent)
        root.pendingDirs = 1
    }

    /// False when the scan held more clone paths than `memberLimit`. The tree is exact, but its
    /// groups are too coarse for `LiveTree`.
    public var canRefreshBranches: Bool { !groups.overflowed }

    /// Runs `body` while no worker is changing the tree.
    public func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    public func snapshot() -> ScanProgress {
        lock.lock(); defer { lock.unlock() }
        return progress
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        lanes.removeAll()
        active.removeAll()
        lock.broadcast()
        lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    /// Blocks until the tree is walked. Call `Aggregator.compute` on the result.
    @discardableResult
    public func run() -> DirNode {
        var st = stat()
        if lstat(rootPath, &st) == 0 { rootDev = st.st_dev }

        lanes = [[(root, rootPath)]]
        active = [0]
        let group = DispatchGroup()
        for _ in 0..<threadCount {
            group.enter()
            let t = Thread { [self] in
                worker()
                group.leave()
            }
            t.stackSize = 1 << 20
            // Efficiency cores: a background sweep should not peg the machine.
            t.qualityOfService = .utility
            t.start()
        }
        group.wait()
        lock.lock()
        progress.finished = true
        lock.unlock()
        return root
    }

    private func worker() {
        let bufSize = 256 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 8)
        defer { buf.deallocate() }

        while true {
            lock.lock()
            while active.isEmpty && busy > 0 && !cancelled { lock.wait() }
            if cancelled || (active.isEmpty && busy == 0) {
                lock.broadcast()
                lock.unlock()
                return
            }
            let (node, path, lane) = take()
            busy += 1
            lock.unlock()

            let listing = read(path: path, parent: node, buf: buf, bufSize: bufSize)

            lock.lock()
            busy -= 1
            // `cancel()` empties the lanes while this read ran; `lane` may no longer exist.
            if cancelled {
                lock.broadcast()
                lock.unlock()
                return
            }
            publish(listing, into: node, lane: lane)
            progress.dirs += 1
            progress.files += listing.files.count + listing.small.count
            progress.reportedBytes += listing.bytes
            if listing.error != 0 { progress.errors += 1 }
            progress.currentPath = path
            lock.broadcast()
            lock.unlock()
        }
    }

    /// Pops from the next non-empty lane. Caller holds the lock.
    private func take() -> (DirNode, String, Int) {
        cursor %= active.count
        let lane = active[cursor]
        let (node, path) = lanes[lane].removeLast()
        if lanes[lane].isEmpty {
            active.remove(at: cursor)
        } else {
            cursor += 1
        }
        return (node, path, lane)
    }

    /// Attaches a listing to the tree and rolls its sizes up. Caller holds the lock.
    private func publish(_ l: Listing, into node: DirNode, lane: Int) {
        node.dirs = l.dirs
        node.files = l.files
        node.small = l.small
        node.readError = l.error
        node.ownReported = l.bytes
        node.ownLogical = l.logical
        node.ownItems = l.files.count + l.small.count
        node.ownCredit = l.credit
        node.ownHardLinkAlloc = l.hardLinkAlloc
        node.groupKeys = l.groupKeys

        // A branch scan reads only the root's subfolders it does not already have.
        let children = node === root && !skipChildren.isEmpty
            ? l.children.filter { !skipChildren.contains($0.0.name) }
            : l.children

        // Live totals. Shared-data credits arrive only in `Aggregator.compute`, so `reclaimableSize`
        // is a lower bound until then. A branch scan's root is not in the tree yet; stop there.
        let pendingDelta = children.count - 1
        let delta = Totals(reported: l.bytes, reclaimable: l.credit, logical: l.logical,
                           items: node.ownItems + l.dirs.count, hardLinkAlloc: l.hardLinkAlloc)
        var a: DirNode? = node
        while let x = a {
            x.totals += delta
            x.pendingDirs += pendingDelta
            a = x === root ? nil : x.parent
        }
        for (child, _) in children { child.pendingDirs = 1 }

        // The root's subfolders each start a lane; deeper folders stay in their parent's lane.
        for child in children {
            let target: Int
            if node === root {
                target = lanes.count
                lanes.append([])
            } else {
                target = lane
            }
            if lanes[target].isEmpty { active.append(target) }
            lanes[target].append(child)
        }
    }

    private func read(path: String, parent node: DirNode, buf: UnsafeMutableRawPointer, bufSize: Int) -> Listing {
        var l = Listing()
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 {
            l.error = errno
            return l
        }
        defer { close(fd) }

        var al = attrlist()
        al.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        al.commonattr = kCmnReturnedAttrs | kCmnError | kCmnName | kCmnDevID | kCmnObjType | kCmnFileID
        al.fileattr = kFileLinkCount | kFileTotalSize | kFileAllocSize
        al.forkattr = kExtPrivateSize | kExtCloneID | kExtFlags | kExtCloneRefCnt

        let prefix = path.hasSuffix("/") ? path : path + "/"

        while true {
            let n = getattrlistbulk(fd, &al, buf, bufSize, kOptCmnExtended)
            if n < 0 {
                l.error = errno
                break
            }
            if n == 0 { break }

            var entry = buf
            for _ in 0..<n {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                var c = entry + 4
                let rCommon = c.loadUnaligned(as: UInt32.self)
                let rFile = (c + 12).loadUnaligned(as: UInt32.self)
                let rFork = (c + 16).loadUnaligned(as: UInt32.self)
                c += 20

                var err: UInt32 = 0
                if rCommon & kCmnError != 0 { err = c.loadUnaligned(as: UInt32.self); c += 4 }
                var name = ""
                if rCommon & kCmnName != 0 {
                    let off = Int(c.loadUnaligned(as: Int32.self))
                    name = String(cString: (c + off).assumingMemoryBound(to: CChar.self))
                    c += 8
                }
                var dev: Int32 = 0
                if rCommon & kCmnDevID != 0 { dev = c.loadUnaligned(as: Int32.self); c += 4 }
                var type: UInt32 = 0
                if rCommon & kCmnObjType != 0 { type = c.loadUnaligned(as: UInt32.self); c += 4 }
                var fileID: UInt64 = 0
                if rCommon & kCmnFileID != 0 { fileID = c.loadUnaligned(as: UInt64.self); c += 8 }

                var linkCount: UInt32 = 1
                var total: Int64 = 0
                var alloc: Int64 = 0
                if rFile & kFileLinkCount != 0 { linkCount = c.loadUnaligned(as: UInt32.self); c += 4 }
                if rFile & kFileTotalSize != 0 { total = c.loadUnaligned(as: Int64.self); c += 8 }
                if rFile & kFileAllocSize != 0 { alloc = c.loadUnaligned(as: Int64.self); c += 8 }

                var priv: Int64 = -1
                var cloneID: UInt64 = 0
                var flags: UInt64 = 0
                var refCnt: UInt32 = 0
                if rFork & kExtPrivateSize != 0 { priv = c.loadUnaligned(as: Int64.self); c += 8 }
                if rFork & kExtCloneID != 0 { cloneID = c.loadUnaligned(as: UInt64.self); c += 8 }
                if rFork & kExtFlags != 0 { flags = c.loadUnaligned(as: UInt64.self); c += 8 }
                if rFork & kExtCloneRefCnt != 0 { refCnt = c.loadUnaligned(as: UInt32.self); c += 4 }

                entry += length
                if err != 0 && name.isEmpty { continue }

                if type == kTypeDir {
                    let child = DirNode(name: name, parent: node)
                    if dev != 0 && rootDev != 0 && dev != rootDev {
                        child.isMountPoint = true
                    } else {
                        l.children.append((child, prefix + name))
                    }
                    l.dirs.append(child)
                } else {
                    let kind: EntryKind = type == kTypeReg ? .file : (type == kTypeLnk ? .symlink : .other)
                    var entry = FileEntry(
                        name: name, kind: kind, logicalSize: total, allocSize: alloc,
                        privateSize: priv, fileID: fileID, linkCount: max(1, linkCount),
                        cloneID: cloneID, cloneRefCount: refCnt, extFlags: flags)
                    l.bytes += alloc
                    l.logical += total
                    let shared = entry.isHardLinked || entry.isCloneGroupMember
                    if entry.isHardLinked {
                        l.hardLinkAlloc += alloc
                        groups.add(.inode(fileID), expected: entry.linkCount,
                                   credit: entry.exclusiveBytes, alloc: alloc, at: node)
                        l.groupKeys.append(.inode(fileID))
                    } else {
                        entry.reclaimable = entry.exclusiveBytes
                        l.credit += entry.reclaimable
                        if entry.isCloneGroupMember {
                            if groups.add(.clone(cloneID), expected: refCnt, credit: entry.sharedBytes, alloc: 0, at: node) {
                                l.groupKeys.append(.clone(cloneID))
                            }
                        }
                    }
                    if alloc >= keepFilesAbove {
                        l.files.append(entry)
                    } else {
                        l.small.count += 1
                        l.small.sharedCount += shared ? 1 : 0
                        l.small.allocSize += alloc
                        l.small.logicalSize += total
                        l.small.exclusive += entry.reclaimable
                    }
                }
            }
        }

        return l
    }
}
