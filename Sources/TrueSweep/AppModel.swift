import AppKit
import Foundation
import SweepCore

/// Values copied out of the tree under the scanner lock, so views never read a tree
/// that workers are still growing.
struct Row: Identifiable {
    let id: String
    let item: ScanItem
    var name: String
    var reported: Int64
    var real: Int64
    let scanning: Bool
    let isDir: Bool
    var hint: String?
    let icon: String
    var facts: [String]
    let deletable: Bool
    /// Second line under the name (Hugging Face labels).
    var subtitle: String?
    var subtitleIsWarning = false
    /// Files outside the item to delete with it, e.g. a model's blobs in the shared store.
    var extraDeletes: [String] = []
    var refsCleanup: [String: String] = [:]
    /// A group of cache entries with no folder of its own; deleting it deletes only `extraDeletes`.
    var isVirtual = false
    /// npm entries whose index lines go when they are deleted.
    var cacheEntries: [CacheEntry] = []
    /// Set on a group row; selecting it opens the group's entries as the next column.
    var groupID: String?

    /// One cache entry inside a group preview column.
    init(entry: CacheEntry, annotation: PathAnnotation?, deletable: Bool, in dir: DirNode) {
        item = .smallFiles(dir)
        id = entry.path
        name = annotation?.title ?? (entry.path as NSString).lastPathComponent
        reported = annotation?.reported ?? entry.size ?? 0
        real = annotation?.real ?? entry.realSize ?? entry.size ?? 0
        scanning = false
        isDir = false
        hint = nil
        icon = entry.kind == .package ? "shippingbox" : "doc.text"
        self.deletable = deletable
        subtitle = annotation?.subtitle
        subtitleIsWarning = annotation?.warning ?? false
        facts = [entry.path] + (entry.companions.isEmpty ? [] : ["+ \(entry.companions.count) content file(s)"])
        isVirtual = true
        extraDeletes = entry.allPaths
        cacheEntries = [entry]
    }

    /// A row standing for several cache entries, e.g. "Superseded versions (173)".
    init(group: CacheGroup, in dir: DirNode) {
        item = .smallFiles(dir)
        id = "\u{1}group-" + group.id
        name = group.title
        reported = group.reported
        real = group.real
        scanning = false
        isDir = false
        hint = nil
        icon = group.deletable ? "tray.full" : "pin"
        deletable = group.deletable
        subtitle = group.subtitle
        subtitleIsWarning = !group.deletable
        facts = ["\(group.entries.count.formatted()) cache entries", group.subtitle]
        isVirtual = true
        extraDeletes = group.entries.flatMap(\.allPaths)
        cacheEntries = group.entries
        groupID = group.id
    }

    init(_ item: ScanItem, annotation: PathAnnotation? = nil, badge: String? = nil) {
        self.item = item
        name = item.name
        reported = item.reported
        real = item.reclaimable
        deletable = item.isDeletable
        switch item {
        case .dir(let d):
            id = d.name + "/"
            scanning = d.isScanning
            isDir = true
            hint = d.cleanupHint
            icon = d.isMountPoint ? "externaldrive" : (d.readError != 0 ? "lock.fill" : "folder.fill")
            var lines = ["\(d.itemCount.formatted()) items"]
            if d.readError != 0 { lines.append("not readable: \(String(cString: strerror(d.readError)))") }
            if d.isMountPoint { lines.append("another volume, not scanned") }
            if !d.isScanning {
                lines.append("hard-link shared \(ByteFormat.string(d.hardLinkSharedSize))")
                lines.append("clone/snapshot shared \(ByteFormat.string(d.cloneSharedSize))")
            }
            facts = lines
        case .file(let f, _):
            id = f.name
            scanning = false
            isDir = false
            hint = nil
            if f.kind == .symlink { icon = "arrow.turn.up.right" }
            else if f.isHardLinked { icon = "link" }
            else if f.mayShareBlocks && f.sharedBytes > 0 { icon = "square.on.square" }
            else { icon = "doc" }
            facts = FileFacts(file: f).lines
        case .smallFiles(let d):
            id = "\u{0}small"
            scanning = false
            isDir = false
            hint = nil
            icon = "doc.on.doc"
            facts = [smallFilesNote(d)]
        }
        if let a = annotation { apply(a, badge: badge) }
    }

    private mutating func apply(_ a: PathAnnotation, badge: String?) {
        if a.title != name { facts.insert("on disk: \(name)", at: 0) }
        name = a.title
        subtitle = a.subtitle
        subtitleIsWarning = a.warning
        if let r = a.reported { reported = r }
        if let r = a.real { real = r }
        extraDeletes = a.extraDeletes
        refsCleanup = a.refsCleanup
        hint = a.badge ?? badge ?? hint
    }
}

struct Column: Identifiable {
    let dir: DirNode
    let rows: [Row]
    let emptyNote: String?
    /// Lists a cache group's entries (opened from a group row) instead of a folder.
    var isGroupPreview = false
    var id: String { "\(ObjectIdentifier(dir).hashValue)" + (isGroupPreview ? "-group" : "") }
}

struct DeleteOutcome {
    let name: String
    let expected: Int64
    let freeBefore: Int64
    let freeAfter: Int64
    let trashed: Bool
    let failures: [String]
}

@MainActor
final class AppModel: ObservableObject {
    @Published var root: DirNode?
    @Published var rootPath: String = NSHomeDirectory()
    @Published var progress: ScanProgress?
    @Published var scanning = false
    @Published var sort: SortKey = .reclaimable { didSet { refresh() } }
    /// Directories opened as columns, starting below root.
    @Published var path: [DirNode] = []
    /// Highlighted row per column index.
    @Published var selected: [Int: Set<String>] = [:]
    /// Rows shown in the detail bar, all from one column; the root when nothing is selected.
    @Published var focus: [Row] = []
    @Published var columns: [Column] = []
    @Published var freeSpace: Int64 = 0
    @Published var lastDelete: DeleteOutcome?
    @Published var snapshotCount = 0
    @Published var busyMessage: String?
    @Published var errorMessage: String?
    @Published var confirmTrash = false
    @Published var confirmPermanent = false
    /// Lockfile search progress, shown in the toolbar.
    @Published var packageStatus: String?
    /// A macOS crash report from an earlier run, offered for reporting once.
    @Published var crashReport: Diagnostics.CrashReport? = Diagnostics.unseenCrash()
    /// Follow changes on disk after a scan. On by default.
    @Published var liveUpdates = UserDefaults.standard.object(forKey: "liveUpdates") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(liveUpdates, forKey: "liveUpdates")
            if !liveUpdates {
                stopWatching()
            } else if live != nil, watcher == nil {
                startWatching(held: false)
                liveNote = "Following changes from now on. Rescan to include changes made while it was off."
            }
        }
    }
    /// A changed folder is being read or merged into the tree.
    @Published var liveUpdating = false
    /// Why folders cannot be refreshed, or why some sizes may be stale.
    @Published var liveNote: String?

    private var scanner: DiskScanner?
    /// The finished scan, kept current by folder refreshes; nil while scanning or when the scan
    /// held too many clone paths to follow.
    private var live: LiveTree?
    private var watcher: FileWatcher?
    /// Changes that arrived while a refresh or a delete was running.
    private var queuedChanges: [LiveTree.Change] = []
    /// Folders to re-read once the running refresh or delete is done.
    private var pendingFollowUps: [ObjectIdentifier: DirNode] = [:]
    private var inFlight: [LiveTree.Refresh] = []
    private var lastAutoRescan: Date?
    private var timer: Timer?
    private var focusKey: (column: Int, ids: Set<String>)?
    /// Hugging Face caches found in the scanned tree, keyed by hub path.
    private var hubAnnotations: [String: [String: HFCacheIndex.Annotation]] = [:]
    private var indexingHubs: Set<String> = []
    private var hubIndexes: [String: HFCacheIndex] = [:]
    private var pendingReveal: String?
    private var pendingGroup: String?
    /// Package caches (bun, npm, uv) seen in a column, their lockfile lens, and the lockfiles.
    private var cacheIndexes: [String: PackageCacheIndex] = [:]
    private var cacheLenses: [String: PackageCacheIndex.Lens] = [:]
    private var indexingCaches: Set<String> = []
    private var locks: LockfileIndex?
    private var locksLoading = false
    /// Group whose entries are shown as the last column: cache root path and group id.
    private var openGroup: (cache: String, group: String)?

    init() {
        refreshFreeSpace()
        checkSnapshots()
        // `TrueSweep <folder>` (or `open TrueSweep.app --args <folder>`) starts scanning right away.
        // `--reveal <path>` opens columns down to a folder below the scan root once they exist.
        let args = Array(CommandLine.arguments.dropFirst())
        // `--open-group <id>` (superseded, unreferenced, regenerable, needed) opens that group's preview.
        if let i = args.firstIndex(of: "--reveal"), i + 1 < args.count {
            pendingReveal = args[i + 1]
        }
        if let i = args.firstIndex(of: "--open-group"), i + 1 < args.count {
            pendingGroup = args[i + 1]
        }
        let valueFlags: Set<String> = ["--reveal", "--open-group"]
        if let start = args.enumerated().first(where: { i, a in !a.hasPrefix("-") && (i == 0 || !valueFlags.contains(args[i - 1])) })?.element {
            DispatchQueue.main.async { self.scan(start) }
        }
    }

    /// Re-reads the visible columns from the tree. Runs on every tick while scanning, so
    /// sizes grow and rows re-sort live.
    func refresh() {
        guard let root else {
            columns = []
            focus = []
            return
        }
        let dirs = [root] + path
        let sort = self.sort
        let key = focusKey
        let openGroupNow = openGroup
        var scopes: [String: Scope] = [:]
        for (hub, notes) in hubAnnotations { scopes[hub] = Scope(notes: notes, groups: [], badge: "🤗") }
        for (cache, lens) in cacheLenses {
            scopes[cache] = Scope(notes: lens.annotations, groups: lens.groups, badge: cacheIndexes[cache]?.kind.badge)
        }
        let build = { () -> ([Column], [Row], [String], [(String, PackageCacheIndex.Kind)]) in
            // A visible folder holding `models--*` folders is a hub; index it even mid-scan.
            let hubCandidates = dirs.filter { d in
                d.dirs.contains { $0.name.hasPrefix("models--") || $0.name.hasPrefix("datasets--") || $0.name.hasPrefix("spaces--") }
            }.map(\.path)
            let caches = dirs.compactMap { d in
                PackageCacheIndex.detect(path: d.path, childNames: d.dirs.map(\.name)).map { (d.path, $0) }
            }
            var cols = dirs.map { d in
                Column(
                    dir: d, rows: Self.rows(of: d, sort: sort, scopes: scopes),
                    emptyNote: d.readError != 0
                        ? "Not readable (\(String(cString: strerror(d.readError))))"
                        : (d.isScanning ? "Scanning…" : "Empty"))
            }
            if let open = openGroupNow, dirs.last?.path == open.cache,
               let scope = scopes[open.cache], let group = scope.groups.first(where: { $0.id == open.group }) {
                let rows = group.entries
                    .map { Row(entry: $0, annotation: scope.notes[$0.path], deletable: group.deletable, in: dirs.last!) }
                    .sorted { ($0.real, $0.reported) > ($1.real, $1.reported) }
                cols.append(Column(dir: dirs.last!, rows: rows, emptyNote: "Empty", isGroupPreview: true))
            }
            var focused = [Row(.dir(root))]
            if let key, key.column < cols.count {
                let rows = cols[key.column].rows.filter { key.ids.contains($0.id) }
                if !rows.isEmpty { focused = rows }
            }
            return (cols, focused, hubCandidates, caches)
        }
        let (cols, focused, hubCandidates, caches) = scanner?.withLock(build) ?? build()
        columns = cols
        focus = focused
        for hub in hubCandidates { indexHub(hub) }
        for (path, kind) in caches { indexCache(path, kind: kind) }
        advanceReveal()
    }

    /// Opens the next column toward `pendingReveal`, one level per refresh.
    private func advanceReveal() {
        if pendingReveal == nil, let group = pendingGroup, let i = columns.lastIndex(where: { !$0.isGroupPreview }),
           let row = columns[i].rows.first(where: { $0.groupID == group }) {
            pendingGroup = nil
            select(column: i, rowIDs: [row.id])
            return
        }
        guard let target = pendingReveal, let last = columns.last else { return }
        let base = last.dir.path
        guard target != base else {
            pendingReveal = nil
            return
        }
        guard target.hasPrefix(base + "/") else { return }
        let next = String(target.dropFirst(base.count + 1).split(separator: "/")[0]) + "/"
        if last.rows.contains(where: { $0.id == next }) {
            select(column: columns.count - 1, rowIDs: [next])
        }
    }

    /// Labels for one recognised cache: per-path annotations plus group rows for its root.
    struct Scope {
        let notes: [String: PathAnnotation]
        let groups: [CacheGroup]
        let badge: String?
    }

    /// Builds a column's rows, relabelling anything inside a recognised cache.
    private nonisolated static func rows(of dir: DirNode, sort: SortKey, scopes: [String: Scope]) -> [Row] {
        let items = dir.items(sortedBy: sort)
        guard !scopes.isEmpty else { return items.map { Row($0) } }
        let base = dir.path
        // Only columns at, inside, or directly above a cache need per-row paths.
        guard let (scopeRoot, scope) = scopes.first(where: { root, _ in
            base == root || base.hasPrefix(root + "/") || (root as NSString).deletingLastPathComponent == base
        }) else { return items.map { Row($0) } }
        var rows = items.map {
            Row($0, annotation: scope.notes[(base as NSString).appendingPathComponent($0.name)], badge: scope.badge)
        }
        // Group rows ("Superseded versions …") stay on top of the cache's own column.
        let groups = base == scopeRoot ? scope.groups.map { Row(group: $0, in: dir) } : []
        switch sort {
        case .reclaimable: rows.sort { ($0.real, $0.reported) > ($1.real, $1.reported) }
        case .reported: rows.sort { $0.reported > $1.reported }
        case .shared: rows.sort { ($0.reported - $0.real) > ($1.reported - $1.real) }
        case .name: break
        }
        return groups + rows
    }

    /// Reads a Hugging Face cache off the main thread, then relabels its rows. The index reads
    /// the cache from disk, so it does not wait for the scan to reach it.
    private func indexHub(_ path: String, force: Bool = false) {
        guard force || (hubAnnotations[path] == nil && !indexingHubs.contains(path)),
              !indexingHubs.contains(path) else { return }
        indexingHubs.insert(path)
        let root = self.root
        Task.detached {
            let index = HFCacheIndex(hubPath: path)
            let notes = index.annotations()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.indexingHubs.remove(path)
                guard self.root === root else { return }
                // Keyed by the path the tree uses; the index may have resolved it further.
                self.hubAnnotations[path] = path == index.hubPath ? notes : Self.rekey(notes, from: index.hubPath, to: path)
                self.hubIndexes[path] = index
                self.refresh()
            }
        }
    }

    private nonisolated static func rekey(
        _ notes: [String: PathAnnotation], from: String, to: String
    ) -> [String: PathAnnotation] {
        Dictionary(uniqueKeysWithValues: notes.map { k, v in
            (k.hasPrefix(from) ? to + k.dropFirst(from.count) : k, v)
        })
    }

    /// Reads a bun, npm or uv cache off the main thread and checks it against lockfiles.
    private func indexCache(_ path: String, kind: PackageCacheIndex.Kind, force: Bool = false) {
        loadLockfiles()
        guard force || cacheIndexes[path] == nil, !indexingCaches.contains(path) else { return }
        indexingCaches.insert(path)
        let root = self.root
        Task.detached {
            let index = PackageCacheIndex(kind: kind, path: path)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.indexingCaches.remove(path)
                guard self.root === root else { return }
                self.cacheIndexes[path] = index
                self.rebuildLens(path)
            }
        }
    }

    /// Sizes come from the tree, so APFS clones shared with node_modules or venvs count as shared.
    private func rebuildLens(_ path: String) {
        guard let index = cacheIndexes[path], let locks, let root else { return }
        let build = {
            index.lens(locks: locks) { e in
                if let s = e.size { return (s, e.realSize ?? s) }
                guard let item = root.item(atPath: e.path) else { return (0, 0) }
                return (item.reported, item.reclaimable)
            }
        }
        cacheLenses[path] = scanner?.withLock(build) ?? build()
        refresh()
    }

    private nonisolated static var lockfileListURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TrueSweep/lockfiles.txt")
    }

    /// Finds and parses every lockfile under home once per session. A list saved by the last
    /// run is used straight away while a fresh search runs.
    private func loadLockfiles() {
        guard !locksLoading, locks == nil else { return }
        locksLoading = true
        let saved = (try? String(contentsOf: Self.lockfileListURL, encoding: .utf8))?
            .split(separator: "\n").map(String.init).filter { FileManager.default.fileExists(atPath: $0) }
        if let saved, !saved.isEmpty {
            packageStatus = "Reading \(saved.count.formatted()) lockfiles from the last search…"
            Task.detached {
                let index = LockfileIndex(lockfiles: saved)
                await MainActor.run { [weak self] in self?.adoptLocks(index) }
            }
        }
        if saved?.isEmpty ?? true { packageStatus = "Finding lockfiles in your home folder…" }
        Task.detached(priority: .userInitiated) {
            let found = LockfileIndex.discover(roots: [NSHomeDirectory()], qos: .userInitiated)
            try? FileManager.default.createDirectory(
                at: Self.lockfileListURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? found.found.joined(separator: "\n").write(to: Self.lockfileListURL, atomically: true, encoding: .utf8)
            guard Set(found.found) != Set(saved ?? []) else {
                await MainActor.run { [weak self] in
                    if self?.locks != nil { self?.packageStatus = nil }
                }
                return
            }
            await MainActor.run { [weak self] in
                self?.packageStatus = "Reading \(found.found.count.formatted()) lockfiles…"
            }
            let index = LockfileIndex(lockfiles: found.found, binary: found.binary)
            await MainActor.run { [weak self] in
                self?.adoptLocks(index)
                self?.packageStatus = nil
            }
        }
    }

    private func adoptLocks(_ index: LockfileIndex) {
        locks = index
        if packageStatus?.hasPrefix("Reading") == true && packageStatus?.contains("last search") == true {
            packageStatus = "Checking for new lockfiles…"
        }
        for path in cacheIndexes.keys { rebuildLens(path) }
    }

    /// The scan may start inside a hub (e.g. on one model folder); look above the root too.
    private func indexHubsAboveRoot() {
        var up = (rootPath as NSString).deletingLastPathComponent
        while up != "/" && !up.isEmpty {
            if HFCacheIndex.isHub(up) { indexHub(up) }
            up = (up as NSString).deletingLastPathComponent
        }
    }

    /// Caches TrueSweep understands that exist on this Mac, for the toolbar menu.
    let knownCaches = KnownCaches.find()

    /// Opens a cache: navigates there when the current scan already covers it, scans it otherwise.
    func open(cache: KnownCaches.Location) {
        let target = cache.path
        if let root, target.hasPrefix(root.path + "/"), !scanning {
            path = []
            selected = [:]
            focusKey = nil
            openGroup = nil
            pendingReveal = target
            refresh()
        } else {
            scan(target)
        }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: rootPath)
        if panel.runModal() == .OK, let url = panel.url {
            scan(url.path)
        }
    }

    func scan(_ target: String) {
        Diagnostics.log("scan \(target)")
        cancel()
        stopWatching()
        for r in inFlight { r.cancel() }
        inFlight = []
        live = nil
        liveNote = nil
        liveUpdating = false
        queuedChanges = []
        pendingFollowUps = [:]
        rootPath = target
        path = []
        selected = [:]
        focusKey = nil
        openGroup = nil
        hubAnnotations = [:]
        hubIndexes = [:]
        cacheIndexes = [:]
        cacheLenses = [:]
        scanning = true
        let s = DiskScanner(rootPath: target)
        scanner = s
        // Browsable from the first tick, like OmniDiskSweeper: sizes fill in as folders finish.
        root = s.root
        refresh()
        indexHubsAboveRoot()
        // Watch from the start; changes made during the scan are applied once it finishes.
        if liveUpdates { startWatching(held: true) }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.scanner === s, self.scanning else { return }
                self.progress = s.snapshot()
                self.refresh()
            }
        }
        Task.detached(priority: .userInitiated) {
            s.run()
            // Hard-link and clone credits are only known once every folder has been seen.
            if !s.isCancelled { s.withLock { Aggregator.compute(s.root) } }
            await MainActor.run { [weak self] in
                guard let self, self.scanner === s else { return }
                self.timer?.invalidate()
                self.progress = s.snapshot()
                if let p = self.progress {
                    Diagnostics.log("scan \(s.isCancelled ? "cancelled" : "finished"): \(p.files) files, \(p.dirs) folders, \(p.errors) unreadable")
                }
                self.scanning = false
                self.scanner = nil
                if s.isCancelled {
                    // A partial tree was never settled: deletes work on it as without groups.
                    LiveTree.release(s.root)
                    self.stopWatching()
                } else if s.canRefreshBranches {
                    self.live = LiveTree(root: s.root)
                    if self.watcher != nil {
                        self.watcher?.setHeld(false)
                    } else if self.liveUpdates {
                        // Turned on mid-scan: changes made during the scan were not seen.
                        self.startWatching(held: false)
                        self.liveNote = "Following changes from now on. Rescan to include changes made during the scan."
                    }
                } else {
                    LiveTree.release(s.root)
                    self.stopWatching()
                    self.liveNote = "Live updates and Refresh are off for this scan: it holds too many cloned files to follow. Rescan to update."
                    Diagnostics.log("live updates off: clone paths over \(DiskScanner.defaultMemberLimit)")
                }
                self.refresh()
                self.refreshFreeSpace()
                // Entry sizes were partial while the scan ran.
                for path in self.cacheIndexes.keys { self.rebuildLens(path) }
            }
        }
    }

    func cancel() {
        if scanning { Diagnostics.log("cancel scan") }
        scanner?.cancel()
        timer?.invalidate()
        if scanning { stopWatching() }
        scanning = false
    }

    // MARK: Live updates

    private func startWatching(held: Bool) {
        guard let root else { return }
        let w = FileWatcher(root: root.name) { batch in
            // The handler runs on the watcher's queue; never wait on main from it.
            Task { @MainActor [weak self] in self?.receive(batch) }
        }
        if held { w.setHeld(true) }
        guard w.start() else {
            Diagnostics.log("live updates: cannot watch \(root.name)")
            return
        }
        watcher = w
    }

    private func stopWatching() {
        watcher?.stop()
        watcher = nil
        queuedChanges = []
    }

    private func receive(_ batch: FileWatcher.Batch) {
        guard let live, !scanning, watcher != nil else { return }
        guard case .changes(let changes) = batch else { return rescanForWatcher() }
        // One change to the tree at a time: a refresh racing a delete could re-add what it removed.
        if liveUpdating || busyMessage != nil {
            queuedChanges += changes
            return
        }
        switch live.plan(changes) {
        case .rescanAll: rescanForWatcher()
        case .refresh(let targets): reread(targets)
        }
    }

    /// FSEvents lost events, the root moved, or a change was too spread out to refresh by
    /// folder. Rescans at most every ten minutes; otherwise says the sizes may be stale.
    private func rescanForWatcher() {
        if let last = lastAutoRescan, Date().timeIntervalSince(last) < 600 {
            liveNote = "Many changes on disk at once; sizes may be out of date. Rescan to update."
            return
        }
        Diagnostics.log("live updates: full rescan")
        lastAutoRescan = Date()
        scan(rootPath)
    }

    /// Whether the selection can be re-read from disk (⌘R).
    var canReread: Bool { live != nil && !scanning && !liveUpdating && busyMessage == nil }

    /// Re-reads rows from disk: a folder with everything below it, a file or the small-files
    /// row by re-reading the folder it is in.
    func reread(_ rows: [Row]) {
        guard canReread else { return }
        var targets: [ObjectIdentifier: (node: DirNode, deep: Bool)] = [:]
        for row in rows where !row.isVirtual {
            switch row.item {
            case .dir(let d) where d.isMountPoint:
                continue
            case .dir(let d) where d.parent == nil:
                // Re-reading the whole root builds a second tree beside the first; rescan instead.
                return scan(rootPath)
            case .dir(let d):
                targets[ObjectIdentifier(d)] = (d, true)
            case .file(_, let d), .smallFiles(let d):
                if targets[ObjectIdentifier(d)] == nil { targets[ObjectIdentifier(d)] = (d, false) }
            }
        }
        Diagnostics.log("refresh \(targets.count) folder(s)")
        reread(Array(targets.values))
    }

    /// Reads folders off the main thread, merges them, then re-reads folders elsewhere whose
    /// hard links or clones changed with them. The watcher holds new changes meanwhile.
    private func reread(_ targets: [(node: DirNode, deep: Bool)], round: Int = 0) {
        guard let live else { return }
        let targets = targets.filter { !$0.node.isDetached }
        guard !targets.isEmpty else { return finishReread() }
        liveUpdating = true
        watcher?.setHeld(true)
        let reads = targets.map { live.prepare($0.node, deep: $0.deep) }
        inFlight = reads
        Task.detached(priority: .utility) {
            for r in reads { r.read() }
            await MainActor.run { [weak self] in
                guard let self, self.live === live else { return }
                self.inFlight = []
                var followUps: [ObjectIdentifier: DirNode] = [:]
                for r in reads {
                    for d in live.apply(r) { followUps[ObjectIdentifier(d)] = d }
                }
                self.afterTreeChange(paths: reads.map(\.path))
                Diagnostics.log("live: re-read \(reads.count) folder(s)\(round > 0 ? ", follow-up" : ""): \(reads.map(\.path).prefix(3).joined(separator: ", "))")
                if !followUps.isEmpty && round < 5 {
                    self.reread(followUps.values.map { ($0, false) }, round: round + 1)
                } else {
                    if !followUps.isEmpty {
                        self.liveNote = "Some shared files changed in many folders at once; Real may be off until you rescan."
                    }
                    self.finishReread()
                }
            }
        }
    }

    private func finishReread() {
        liveUpdating = false
        if live?.needsRescan == true {
            liveNote = "A new hard link or clone of a small file was found; Real may be overstated somewhere until you rescan."
        }
        drainLive()
    }

    /// Runs what waited for the last refresh or delete: follow-ups first, then queued changes.
    private func drainLive() {
        guard canReread else { return }
        let w = watcher
        if !pendingFollowUps.isEmpty {
            let followUps = pendingFollowUps.values.map { ($0, false) }
            pendingFollowUps = [:]
            return reread(followUps)
        }
        if !queuedChanges.isEmpty {
            let changes = queuedChanges
            queuedChanges = []
            receive(.changes(changes))
        }
        // `receive` may have started a refresh, or a rescan with a new watcher of its own.
        if !liveUpdating, !scanning, watcher === w { w?.setHeld(false) }
    }

    /// After folders were re-read: point the open columns at the current nodes and re-read
    /// the caches inside them.
    private func afterTreeChange(paths: [String]) {
        remapPath()
        func touches(_ p: String, _ q: String) -> Bool { p == q || p.hasPrefix(q + "/") || q.hasPrefix(p + "/") }
        for hub in hubAnnotations.keys where paths.contains(where: { touches($0, hub) }) {
            indexHub(hub, force: true)
        }
        for (cache, index) in cacheIndexes where paths.contains(where: { touches($0, cache) }) {
            indexCache(cache, kind: index.kind, force: true)
        }
        refresh()
    }

    /// A deep refresh replaces the nodes below it: follow the open columns by name, and close
    /// the ones whose folder is gone.
    private func remapPath() {
        guard let root else { return }
        var d = root
        var current: [DirNode] = []
        for old in path {
            guard let next = d.dirs.first(where: { $0.name == old.name }) else { break }
            current.append(next)
            d = next
        }
        if current.count < path.count {
            // Like after a delete: keep the last folder that still exists open and focused.
            selected = selected.filter { $0.key < current.count }
            focusKey = current.isEmpty ? nil : (current.count - 1, [current[current.count - 1].name + "/"])
            openGroup = nil
        }
        path = current
    }

    /// One row opens its folder as the next column; several rows (⌘/⇧-click) stay in this
    /// column and are acted on together.
    func select(column: Int, rowIDs: Set<String>) {
        guard column < columns.count, !rowIDs.isEmpty else { return }
        let rows = columns[column].rows.filter { rowIDs.contains($0.id) }
        guard !rows.isEmpty else { return }
        selected = selected.filter { $0.key < column }
        selected[column] = rowIDs
        // Picking entries inside a group preview leaves the columns as they are.
        if !columns[column].isGroupPreview {
            path = Array(path.prefix(column))
            openGroup = nil
            if rows.count == 1, !rows[0].isVirtual, case .dir(let d) = rows[0].item {
                path.append(d)
            } else if rows.count == 1, let group = rows[0].groupID {
                openGroup = (columns[column].dir.path, group)
            }
        }
        focusKey = (column, rowIDs)
        refresh()
    }

    func reveal(_ items: [ScanItem]) {
        NSWorkspace.shared.activateFileViewerSelecting(items.map { URL(fileURLWithPath: $0.path) })
    }

    func delete(_ rows: [Row], permanently: Bool) {
        guard let root, let column = focusKey?.column else { return }
        let rows = rows.filter(\.deletable)
        // Group rows have no folder of their own; only their entries are deleted.
        let items = rows.filter { !$0.isVirtual }.map(\.item)
        let cacheEntries = rows.flatMap(\.cacheEntries)
        guard !rows.isEmpty else { return }
        let expected = rows.reduce(0) { $0 + $1.real }
        var extras = rows.flatMap(\.extraDeletes)
        var refsCleanup = rows.reduce(into: [String: String]()) { $0.merge($1.refsCleanup) { a, b in a + "\n" + b } }
        // Several models from one cache: plan them together so blobs only they share go too.
        for index in hubIndexes.values {
            let repos = items.compactMap { index.repo(atPath: $0.path) }
            guard repos.count > 1 else { continue }
            let repoPaths = Set(repos.map(\.path))
            let own = rows.filter { repoPaths.contains($0.item.path) }
            let joint = index.plan(for: repos)
            extras.removeAll { path in own.contains { $0.extraDeletes.contains(path) } }
            for r in own { for k in r.refsCleanup.keys { refsCleanup[k] = nil } }
            extras += joint.extraDeletes
            refsCleanup.merge(joint.refsCleanup) { _, b in b }
        }
        extras = Array(Set(extras)).sorted()
        let label = rows.count == 1 ? rows[0].name : "\(rows.count) items"
        let before = currentFreeSpace()
        busyMessage = permanently ? "Deleting \(label)…" : "Moving \(label) to Trash…"
        let targets = items.map { ($0, URL(fileURLWithPath: $0.path)) }
        Task.detached {
            var done: [Int] = []
            var failures: [String] = []
            for (i, (item, url)) in targets.enumerated() {
                do {
                    if permanently {
                        try FileManager.default.removeItem(at: url)
                    } else {
                        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    }
                    done.append(i)
                } catch {
                    failures.append("\(item.name): \(error.localizedDescription)")
                }
            }
            // Blobs that belonged only to the deleted models, or a group's cache entries;
            // skipped if a selected folder itself failed.
            var removedExtras: [String] = []
            if failures.isEmpty {
                let (ok, errs) = AppModel.removeMany(extras, permanently: permanently)
                removedExtras = ok
                failures += errs
                HFCacheIndex.applyRefsCleanup(refsCleanup)
                let gone = Set(ok)
                PackageCacheIndex.pruneIndex(cacheEntries.filter { gone.contains($0.path) })
            }
            // APFS frees blocks asynchronously; give it a moment before measuring.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let removed = done.map { targets[$0].0 }
            let freedExpected = done.reduce(0) { $0 + rows[$1].real }
            let extrasDone = removedExtras
            let failed = failures
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.busyMessage = nil
                if !failed.isEmpty { self.errorMessage = failed.joined(separator: "\n") }
                // A rescan meanwhile replaced the tree; it already reflects the delete.
                guard self.root === root else { return }
                guard !removed.isEmpty || !extrasDone.isEmpty else { return self.drainLive() }
                // A live update may have replaced some of these nodes meanwhile.
                let items = (removed + extrasDone.compactMap { root.item(atPath: $0) }).filter { item in
                    switch item {
                    case .dir(let d): return !d.isDetached
                    case .file(_, let d), .smallFiles(let d): return !d.isDetached
                    }
                }
                let followUps = Aggregator.remove(items, root: root)
                self.refreshFreeSpace()
                self.lastDelete = DeleteOutcome(
                    name: label,
                    expected: failed.isEmpty ? expected : freedExpected, freeBefore: before,
                    freeAfter: self.freeSpace, trashed: !permanently, failures: failed)
                self.afterDelete(inColumn: column)
                for hub in self.hubAnnotations.keys { self.indexHub(hub, force: true) }
                for (path, index) in self.cacheIndexes { self.indexCache(path, kind: index.kind, force: true) }
                // Other links or clones of what was deleted now count differently.
                for d in followUps { self.pendingFollowUps[ObjectIdentifier(d)] = d }
                self.drainLive()
            }
        }
    }

    /// Deleted rows all came from `column`; drop everything right of it and refocus its folder.
    private func afterDelete(inColumn column: Int) {
        if column < columns.count, columns[column].isGroupPreview, let open = openGroup {
            // Entries deleted from a preview: keep it open and focus its group row again.
            selected[column] = nil
            focusKey = (column - 1, ["\u{1}group-" + open.group])
            refresh()
            return
        }
        openGroup = nil
        path = Array(path.prefix(column))
        selected = selected.filter { $0.key < column }
        focusKey = column == 0 ? nil : (column - 1, [path[column - 1].name + "/"])
        refresh()
    }

    /// Deletes many paths. Trashing thousands of cache entries one by one floods the Trash, so
    /// they are first renamed into one folder beside them (same volume, instant) and that folder
    /// is trashed as a single item.
    nonisolated static func removeMany(_ paths: [String], permanently: Bool) -> (removed: [String], failures: [String]) {
        Diagnostics.log("\(permanently ? "delete" : "trash") \(paths.count) item(s), first \(paths.first ?? "")")
        var removed: [String] = []
        var failures: [String] = []
        let fm = FileManager.default
        func fail(_ path: String, _ error: Error) {
            failures.append("\((path as NSString).lastPathComponent): \(error.localizedDescription)")
        }
        if permanently || paths.count <= 20 {
            for path in paths {
                do {
                    if permanently { try fm.removeItem(atPath: path) }
                    else { try fm.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil) }
                    removed.append(path)
                } catch { fail(path, error) }
            }
            return (removed, failures)
        }
        var common = (paths[0] as NSString).deletingLastPathComponent
        while !paths.allSatisfy({ $0.hasPrefix(common + "/") }) {
            common = (common as NSString).deletingLastPathComponent
        }
        let stamp = Int(Date().timeIntervalSince1970)
        let staging = common + "/TrueSweep cleanup \(stamp)"
        do {
            try fm.createDirectory(atPath: staging, withIntermediateDirectories: false)
        } catch {
            return ([], ["staging folder: \(error.localizedDescription)"])
        }
        for (i, path) in paths.enumerated() {
            do {
                try fm.moveItem(atPath: path, toPath: staging + "/\(i)-" + (path as NSString).lastPathComponent)
                removed.append(path)
            } catch { fail(path, error) }
        }
        do {
            try fm.trashItem(at: URL(fileURLWithPath: staging), resultingItemURL: nil)
        } catch {
            failures.append("TrueSweep cleanup folder left at \(staging): \(error.localizedDescription)")
        }
        return (removed, failures)
    }

    func refreshFreeSpace() {
        freeSpace = currentFreeSpace()
    }

    private func currentFreeSpace() -> Int64 {
        var fs = statfs()
        guard statfs(rootPath, &fs) == 0 else { return 0 }
        return Int64(fs.f_bavail) * Int64(fs.f_bsize)
    }

    /// Local APFS snapshots keep deleted blocks alive until they expire.
    private func checkSnapshots() {
        Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
            p.arguments = ["listlocalsnapshots", "/"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = Pipe()
            guard (try? p.run()) != nil else { return }
            p.waitUntilExit()
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let count = out.split(separator: "\n").filter { $0.contains("com.apple") }.count
            await MainActor.run { [weak self] in self?.snapshotCount = count }
        }
    }
}
