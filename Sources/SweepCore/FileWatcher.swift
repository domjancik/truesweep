import CoreServices
import Foundation

/// Watches a folder with FSEvents and hands over changed folders in coalesced batches.
///
/// Events are directory-level: FSEvents reports the folder whose entries changed. The stream's
/// own latency groups events first; on top of that a batch is held until changes stop for
/// `quiet` seconds, or at most `maxHold` seconds after its first change, so a burst such as
/// `rm -rf node_modules` arrives as one batch. Nothing polls: with no changes the watcher costs
/// nothing.
public final class FileWatcher: @unchecked Sendable {
    public enum Batch: Sendable {
        case changes([LiveTree.Change])
        /// Events were dropped or the watched folder itself moved: only a full rescan is exact.
        case rescanAll
    }

    public struct Stats: Sendable {
        public var events = 0
        public var batches = 0
    }

    public let root: String
    private let latency: Double
    private let quiet: Double
    private let maxHold: Double
    private let ignoreSelf: Bool
    private let handler: @Sendable (Batch) -> Void
    private let queue = DispatchQueue(label: "truesweep.fsevents", qos: .utility)
    private var stream: FSEventStreamRef?

    // Touched only on `queue`.
    private var pending: [String: Bool] = [:]
    private var rescan = false
    private var firstPending: DispatchTime?
    private var flushItem: DispatchWorkItem?
    private var held = false
    private var _stats = Stats()

    /// `handler` runs on the watcher's queue, where `stats` and `stop()` also wait: hand the
    /// batch on asynchronously, and never call either while holding a lock the handler takes.
    /// With `ignoreSelf`, changes this process makes (the app's own deletes, which already
    /// update the tree) are not reported.
    public init(root: String, latency: Double = 0.3, quiet: Double = 0.3, maxHold: Double = 3,
                ignoreSelf: Bool = true, handler: @escaping @Sendable (Batch) -> Void) {
        self.root = root
        self.ignoreSelf = ignoreSelf
        self.latency = latency
        self.quiet = quiet
        self.maxHold = maxHold
        self.handler = handler
    }

    deinit { stop() }

    public var stats: Stats { queue.sync { _stats } }

    /// Starts watching. Changes from this point on are reported, including ones made while a
    /// scan of the folder is still running.
    @discardableResult
    public func start() -> Bool {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagWatchRoot | (ignoreSelf ? kFSEventStreamCreateFlagIgnoreSelf : 0))
        guard let s = FSEventStreamCreate(
            nil, fsEventsCallback, &context, [root] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags)
        else { return false }
        FSEventStreamSetDispatchQueue(s, queue)
        guard FSEventStreamStart(s) else {
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            return false
        }
        stream = s
        return true
    }

    public func stop() {
        guard let s = stream else { return }
        stream = nil
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        queue.sync {
            flushItem?.cancel()
            pending = [:]
            rescan = false
            firstPending = nil
            held = false
        }
    }

    /// While held, changes accumulate and are delivered as one batch when released.
    public func setHeld(_ value: Bool) {
        queue.async { [self] in
            held = value
            if !held { schedule(force: true) }
        }
    }

    fileprivate func receive(_ paths: [String], _ flags: [FSEventStreamEventFlags]) {
        let mustScan = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
        let dropped = FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)
        let rootChanged = FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)
        let ignored = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)
        for (path, f) in zip(paths, flags) {
            if f & ignored != 0 { continue }
            _stats.events += 1
            if f & (dropped | rootChanged) != 0 {
                rescan = true
                continue
            }
            var p = path
            while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
            pending[p] = (pending[p] ?? false) || f & mustScan != 0
        }
        if firstPending == nil { firstPending = .now() }
        schedule(force: false)
    }

    private func schedule(force: Bool) {
        flushItem?.cancel()
        guard !held, rescan || !pending.isEmpty, let first = firstPending else { return }
        let deadline = force ? DispatchTime.now() : min(.now() + quiet, first + maxHold)
        let item = DispatchWorkItem { [weak self] in self?.flush() }
        flushItem = item
        queue.asyncAfter(deadline: deadline, execute: item)
    }

    private func flush() {
        guard !held else { return }
        let batch: Batch = rescan ? .rescanAll : .changes(pending.map { LiveTree.Change(path: $0.key, deep: $0.value) })
        pending = [:]
        rescan = false
        firstPending = nil
        _stats.batches += 1
        handler(batch)
    }
}

private func fsEventsCallback(
    _ stream: ConstFSEventStreamRef, _ info: UnsafeMutableRawPointer?, _ count: Int,
    _ paths: UnsafeMutableRawPointer, _ flags: UnsafePointer<FSEventStreamEventFlags>,
    _ ids: UnsafePointer<FSEventStreamEventId>
) {
    guard let info else { return }
    let watcher = Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue()
    let cPaths = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
    let list = (0..<count).map { String(cString: cPaths[$0]) }
    watcher.receive(list, Array(UnsafeBufferPointer(start: flags, count: count)))
}
