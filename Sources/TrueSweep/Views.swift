import AppKit
import SwiftUI
import SweepCore

@main
struct TrueSweepApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model: AppModel
    @StateObject private var updater: Updater

    init() {
        Diagnostics.start()
        _model = StateObject(wrappedValue: AppModel())
        _updater = StateObject(wrappedValue: Updater())
    }

    var body: some Scene {
        WindowGroup("TrueSweep") {
            ContentView()
                .environmentObject(model)
                .environmentObject(updater)
                .frame(minWidth: 900, minHeight: 560)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                if updater.enabled {
                    Button("Check for Updates…") { Task { await updater.check(userInitiated: true) } }
                }
                Button("Show Logs in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([Diagnostics.logFile])
                }
            }
            CommandGroup(after: .toolbar) {
                Toggle("Follow Changes on Disk", isOn: $model.liveUpdates)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Launched as a bare SwiftPM binary there is no bundle telling AppKit this is a GUI app.
        // An app bundle is activated by Launch Services, or stays behind when opened with -g.
        guard Bundle.main.bundleIdentifier == nil else { return }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var updater: Updater

    var body: some View {
        VStack(spacing: 0) {
            Toolbar()
            if let report = model.crashReport {
                CrashBanner(report: report)
            }
            if let release = updater.available {
                UpdateBanner(release: release)
            }
            if model.snapshotCount > 0 {
                Banner(text: "\(model.snapshotCount) local Time Machine snapshot(s) on this Mac. Data they captured stays on disk after you delete it, until macOS expires them (about 24 hours). List them with: tmutil listlocalsnapshots /")
            }
            Divider()
            if let root = model.root {
                ColumnBrowser(root: root)
            } else {
                EmptyState()
            }
            Divider()
            DetailBar()
        }
        .alert("Delete failed", isPresented: Binding(
            get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert("Updates", isPresented: Binding(
            get: { updater.error != nil || (updater.status != nil && updater.available == nil) },
            set: { if !$0 { updater.error = nil; updater.status = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(updater.error ?? updater.status ?? "")
        }
    }
}

struct CrashBanner: View {
    @EnvironmentObject var model: AppModel
    let report: Diagnostics.CrashReport

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "ant.fill").foregroundStyle(.red)
            Text("TrueSweep crashed on \(report.date.formatted(date: .abbreviated, time: .shortened)). Reporting it helps fix it.")
                .font(.caption)
            Spacer()
            Button("Report on GitHub…") {
                NSWorkspace.shared.open(Diagnostics.issueURL(for: report))
                dismiss()
            }
            Button("Show Report") { NSWorkspace.shared.activateFileViewerSelecting([report.url, Diagnostics.logFile]) }
            Button("Dismiss") { dismiss() }
        }
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color.red.opacity(0.10))
    }

    private func dismiss() {
        Diagnostics.markSeen(report)
        model.crashReport = nil
    }
}

struct UpdateBanner: View {
    @EnvironmentObject var updater: Updater
    let release: Updater.Release

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.green)
            Text("TrueSweep \(release.version) is available (you have \(Diagnostics.version)).").font(.caption)
            Spacer()
            if let status = updater.status {
                ProgressView().controlSize(.small)
                Text(status).font(.caption).foregroundStyle(.secondary)
            } else {
                Button("What's New") { NSWorkspace.shared.open(release.page) }
                Button("Update and Relaunch") { updater.install(release) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color.green.opacity(0.10))
    }
}

struct Banner: View {
    let text: String
    var body: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).font(.caption)
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color.orange.opacity(0.12))
    }
}

struct Toolbar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Button { model.scan(NSHomeDirectory()) } label: { Label("Home", systemImage: "house") }
            Button { model.scan("/System/Volumes/Data") } label: { Label("Whole Disk", systemImage: "internaldrive") }
            Button { model.choose() } label: { Label("Choose…", systemImage: "folder") }
            Menu {
                ForEach(model.knownCaches, id: \.self) { cache in
                    Button("\(cache.label)  —  \((cache.path as NSString).abbreviatingWithTildeInPath)") {
                        model.open(cache: cache)
                    }
                }
            } label: {
                Label("Caches", systemImage: "archivebox")
            }
            .fixedSize()
            .disabled(model.knownCaches.isEmpty)
            if model.root != nil && !model.scanning {
                Button { model.scan(model.rootPath) } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
            if model.scanning {
                Button("Stop") { model.cancel() }
                ProgressView().controlSize(.small)
                if let p = model.progress {
                    Text("\(p.files.formatted()) files · \(ByteFormat.string(p.reportedBytes))")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Spacer()
            if model.liveUpdating {
                ProgressView().controlSize(.mini)
                Text("Updating").font(.caption).foregroundStyle(.secondary)
            }
            if let note = model.liveNote {
                Image(systemName: "info.circle").foregroundStyle(.secondary).help(note)
                Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(note)
            }
            if let status = model.packageStatus {
                ProgressView().controlSize(.small)
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Picker("Sort", selection: $model.sort) {
                ForEach(SortKey.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: 260)
            Text("Free \(ByteFormat.string(model.freeSpace))")
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
        .padding(10)
    }
}

struct EmptyState: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 10) {
            Spacer()
            if model.scanning {
                Text("Scanning \(model.rootPath)…").font(.title3)
                if let p = model.progress {
                    Text(p.currentPath).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .padding(.horizontal, 40)
                }
            } else {
                Image(systemName: "externaldrive.badge.questionmark").font(.system(size: 44)).foregroundStyle(.secondary)
                Text("Pick a folder to scan").font(.title3)
                Text("Real = bytes freed by deleting. Hard links and APFS clones (pnpm, bun, cp -c) are counted once, and only where every copy lives.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

struct ColumnBrowser: View {
    @EnvironmentObject var model: AppModel
    let root: DirNode

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(Array(model.columns.enumerated()), id: \.element.id) { index, column in
                        ColumnView(index: index, column: column)
                            .frame(width: 340)
                            .id(index)
                        Divider()
                    }
                }
            }
            .onChange(of: model.path.count) { count in
                withAnimation { proxy.scrollTo(count, anchor: .trailing) }
            }
        }
    }
}

struct ColumnView: View {
    @EnvironmentObject var model: AppModel
    let index: Int
    let column: Column

    var body: some View {
        let scale = max(1, column.rows.map { max($0.reported, $0.real) }.max() ?? 1)
        List(column.rows, selection: Binding(
            get: { model.selected[index] ?? [] },
            set: { model.select(column: index, rowIDs: $0) })
        ) { row in
            RowView(row: row, scale: scale).tag(row.id)
        }
        .listStyle(.plain)
        .contextMenu(forSelectionType: String.self) { ids in
            let rows = column.rows.filter { ids.contains($0.id) && !$0.isVirtual }
            if !rows.isEmpty {
                Button(rows.count == 1 && rows[0].isDir ? "Refresh Folder" : "Refresh") { model.reread(rows) }
                    .disabled(!model.canReread)
                Button("Reveal in Finder") { model.reveal(rows.map(\.item)) }
            }
        }
        .overlay {
            if column.rows.isEmpty, let note = column.emptyNote {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct RowView: View {
    let row: Row
    let scale: Int64

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: row.icon).foregroundStyle(row.isDir ? Color.accentColor : .secondary).frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.name).lineLimit(1).truncationMode(.middle)
                    if let subtitle = row.subtitle {
                        Text(subtitle).font(.caption2).lineLimit(1).truncationMode(.tail)
                            .foregroundStyle(row.subtitleIsWarning ? Color.orange : .secondary)
                    }
                }
                if let hint = row.hint {
                    Text(hint).font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                }
                Spacer(minLength: 4)
                if row.scanning {
                    ProgressView().controlSize(.mini)
                }
                VStack(alignment: .trailing, spacing: 0) {
                    Text(ByteFormat.string(row.real)).font(.system(.body, design: .rounded).weight(.semibold))
                        .foregroundStyle(row.scanning ? .secondary : .primary)
                    if row.reported != row.real {
                        Text(ByteFormat.string(row.reported)).font(.caption2).strikethrough().foregroundStyle(.secondary)
                    }
                }
                .monospacedDigit()
                if row.isDir {
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            SizeBar(real: row.real, reported: row.reported, scale: scale)
        }
        .padding(.vertical, 2)
        .help(([row.scanning ? "Still scanning; sizes so far" : nil].compactMap { $0 } + row.facts).joined(separator: "\n"))
    }
}

struct SizeBar: View {
    let real: Int64
    let reported: Int64
    let scale: Int64

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let total = CGFloat(reported) / CGFloat(scale) * w
            let realW = CGFloat(real) / CGFloat(scale) * w
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.25)).frame(width: max(total, 2))
                Capsule().fill(Color.green.opacity(0.85)).frame(width: max(realW, real > 0 ? 2 : 0))
            }
        }
        .frame(height: 4)
    }
}

struct FileFacts {
    let file: FileEntry
    var lines: [String] {
        var out = [
            "Logical size \(ByteFormat.string(file.logicalSize)) · allocated \(ByteFormat.string(file.allocSize))",
        ]
        if file.privateSize >= 0 {
            out.append("APFS private (freed on delete) \(ByteFormat.string(file.privateSize))")
        }
        if file.isHardLinked {
            out.append(file.linksOutsideScan > 0
                ? "Hard link: \(file.linkCount) links, \(file.linksOutsideScan) outside the scanned folder"
                : "Hard link: \(file.linkCount) links, all inside the scanned folder")
        }
        if file.mayShareBlocks && file.sharedBytes > 0 {
            out.append(file.cloneRefCount > 1
                ? "APFS clone: shares data with \(file.cloneRefCount - 1) other file(s)"
                : "Shares \(ByteFormat.string(file.sharedBytes)) with a clone or snapshot")
        }
        return out
    }
}

struct DetailBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let rows = model.focus
        let deletable = rows.filter(\.deletable)
        let real = rows.reduce(0) { $0 + $1.real }
        let reported = rows.reduce(0) { $0 + $1.reported }
        let scanning = rows.contains(where: \.scanning)
        let title = rows.count == 1 ? rows[0].name : "\(rows.count) items"
        HStack(alignment: .top, spacing: 16) {
            if let first = rows.first {
                VStack(alignment: .leading, spacing: 4) {
                    Text(rows.count == 1 ? first.item.path : "\(rows.count) items selected in \((first.item.path as NSString).deletingLastPathComponent)")
                        .font(.callout).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    HStack(spacing: 14) {
                        Metric(label: scanning ? "Real so far (shared data credited at the end)" : "Real (freed if deleted)",
                               value: real, color: .green)
                        Metric(label: scanning ? "Reported so far" : "Reported", value: reported, color: .secondary)
                        Metric(label: "Shared elsewhere", value: reported - real, color: .orange)
                    }
                    Text(rows.count == 1
                        ? first.facts.joined(separator: " · ")
                        : "Sum of each item's Real. Data shared only among the selected items is not counted, so deleting them may free more.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    if let d = model.lastDelete { LastDeleteView(outcome: d) }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    if let msg = model.busyMessage {
                        HStack { ProgressView().controlSize(.small); Text(msg).font(.caption) }
                    } else {
                        HStack {
                            Button("Refresh") { model.reread(rows) }
                                .keyboardShortcut("r", modifiers: .command)
                                .disabled(!model.canReread)
                                .help("Re-read the selection from disk (⌘R). Rescan (⇧⌘R) reads everything again.")
                            Button("Reveal in Finder") { model.reveal(rows.map(\.item)) }
                        }
                        HStack {
                            Button("Move to Trash") { model.confirmTrash = true }
                                .keyboardShortcut(.delete, modifiers: .command)
                            Button("Delete Now…", role: .destructive) { model.confirmPermanent = true }
                        }
                        // Real sizes are final only after the scan; deleting mid-scan would race the workers.
                        .disabled(deletable.isEmpty || model.scanning || model.liveUpdating)
                    }
                }
                .confirmationDialog("Move \(title) to Trash?", isPresented: $model.confirmTrash) {
                    Button("Move to Trash") { model.delete(deletable, permanently: false) }
                } message: {
                    Text(confirmText(deletable, permanent: false))
                }
                .confirmationDialog("Permanently delete \(title)?", isPresented: $model.confirmPermanent) {
                    Button("Delete Permanently", role: .destructive) { model.delete(deletable, permanently: true) }
                } message: {
                    Text(confirmText(deletable, permanent: true))
                }
            } else {
                Text("Select an item").foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(12)
        .frame(minHeight: 96)
    }

    private func confirmText(_ rows: [Row], permanent: Bool) -> String {
        let real = ByteFormat.string(rows.reduce(0) { $0 + $1.real })
        var names = rows.prefix(8).map(\.name).joined(separator: "\n")
        if rows.count > 8 { names += "\n…and \(rows.count - 8) more" }
        var lead = permanent
            ? "This cannot be undone. Expected to free at least \(real)."
            : "Frees at least \(real) once the Trash is emptied."
        let groupEntries = rows.filter(\.isVirtual).reduce(0) { $0 + $1.extraDeletes.count }
        let extras = rows.filter { !$0.isVirtual }.flatMap(\.extraDeletes).filter { !$0.hasSuffix(".refs") }
        if groupEntries > 0 {
            lead += "\n\nDeletes \(groupEntries.formatted()) cache entries no lockfile on this Mac pins. A project you have elsewhere (another disk, a remote checkout) may download them again."
            if !permanent && groupEntries > 20 {
                lead += " They go to the Trash as one \"TrueSweep cleanup\" folder."
            }
        }
        if !extras.isEmpty {
            lead += "\n\nAlso removes \(extras.count) file(s) this model alone uses from the shared Hugging Face blob store."
        }
        if rows.contains(where: \.subtitleIsWarning) {
            lead += "\n\nWarning: a selected blob is still used by a model, which will stop loading. Delete the model folder instead."
        }
        return rows.count == 1 ? lead : lead + "\n\n" + names
    }
}

struct Metric: View {
    let label: String
    let value: Int64
    let color: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(ByteFormat.string(value)).font(.system(.title3, design: .rounded).weight(.semibold)).monospacedDigit()
                .foregroundStyle(color)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

struct LastDeleteView: View {
    let outcome: DeleteOutcome
    var body: some View {
        let measured = outcome.freeAfter - outcome.freeBefore
        Text(outcome.trashed
            ? "Trashed \(outcome.name): \(ByteFormat.string(outcome.expected)) frees when Trash is emptied."
            : "Deleted \(outcome.name): expected \(ByteFormat.string(outcome.expected)), volume free space changed by \(ByteFormat.string(measured))."
              + (outcome.failures.isEmpty ? "" : " \(outcome.failures.count) failed."))
            .font(.caption).foregroundStyle(.blue)
    }
}

func smallFilesNote(_ d: DirNode) -> String {
    "Files under 1 MB, summed to keep memory low: \((d.small.count - d.sharedSmallFileCount).formatted()) unshared, \(d.sharedSmallFileCount.formatted()) hard-linked or cloned."
}
