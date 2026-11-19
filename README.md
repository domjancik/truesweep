# TrueSweep

**[truesweep.vercel.app](https://truesweep.vercel.app)** · [Download](https://github.com/domjancik/truesweep/releases/latest/download/TrueSweep.zip)

OmniDiskSweeper-style column browser for macOS that shows what deleting a folder **actually frees**.

Naive disk tools sum each path's allocated size. On APFS that overstates cleanups badly:

- **pnpm / bun** install `node_modules` as APFS clones (`clonefile`) of their global store, or as hard links. A 5 GB `node_modules` can free 7 MB.
- **Hard links** count once per path.
- **Local Time Machine snapshots** keep deleted blocks alive.

TrueSweep shows two numbers per item:

| Column | Meaning |
|---|---|
| **Real** (green, bold) | Bytes the volume gets back if you delete this item. Lower bound. |
| Reported (struck through) | What Finder / OmniDiskSweeper / `du` without dedup would show. |

## How "Real" is computed

Per file, the scanner reads `getattrlistbulk(2)` with APFS extended attributes:

- `ATTR_CMNEXT_PRIVATESIZE`: bytes not trapped in a clone or snapshot, i.e. freed immediately on delete.
- `ATTR_CMNEXT_CLONEID` + `ATTR_CMNEXT_CLONE_REFCNT`: pure clones share a clone id; refcount = group size.
- `ATTR_FILE_LINKCOUNT` + file id: hard links.

Then for a directory D:

1. Unshared files contribute their private size.
2. A hard-linked inode contributes its private size only if **all** its links are inside D (credited at the lowest common ancestor of its links). Links outside the scanned folder make it never reclaimable from here.
3. A pure clone group contributes its shared blocks only if **all** members are inside D. Clones of pnpm/bun stores outside D stay at zero.

Partial clones, clone members that are also hard-linked, and snapshot-trapped blocks are never credited, so Real is a lower bound.

After a delete the app re-totals the tree it already holds. Copies whose siblings you just deleted may now be freeable; Rescan credits them.

## Install

Download `TrueSweep.zip` from the [latest release](https://github.com/domjancik/truesweep/releases/latest) (universal, macOS 14+), or see [the website](https://truesweep.vercel.app). The app is signed with a self-made certificate and is not notarized: on first launch, allow it under System Settings → Privacy & Security → **Open Anyway**, or run `xattr -dr com.apple.quarantine /Applications/TrueSweep.app`.

Grant **Full Disk Access** to the app (or Terminal for the CLI) to read `~/Library` containers; unreadable folders show as such.

## Build

```sh
./scripts/bundle.sh          # builds TrueSweep.app (release, version 0.0.0, no auto-update)
open TrueSweep.app
```

Or the CLI:

```sh
swift build -c release --product tsweep
.build/release/tsweep ~/dev --depth 2 --top 20 [--sort real|reported|shared] [--threads N] [--all-files]
```

Tests: `./scripts/test.sh`. CommandLineTools does not always find the Swift Testing macro plugin, so the script passes its path explicitly.

`scripts/make-signing-cert.sh` creates the self-signed "TrueSweep Local Signing" identity in its own keychain (empty password). Builds signed with one identity keep their Full Disk Access grant across rebuilds and updates.

## Releases and updates

Every push to `main` runs `.github/workflows/release.yml`: tests, a universal build via `scripts/release.sh`, signing with the project identity (secrets `SIGNING_P12`, `SIGNING_P12_PASSWORD`), and a GitHub release `v0.1.<run number>` with `TrueSweep.zip` and `tsweep-macos.tar.gz`.

Release builds check the latest release at launch and every 6 hours. **Update and Relaunch** downloads it, checks that it is signed by the same identity as the running app, swaps the bundle and relaunches. Local builds (version 0.0.0) never update themselves.

## Crash reports

The app logs launches, scans, deletes and updates to `~/Library/Logs/TrueSweep/truesweep.log`. A crash adds the Swift error message and a backtrace there; macOS writes its own report to `~/Library/Logs/DiagnosticReports/TrueSweep-*.ips`. On the next launch a banner offers **Report on GitHub…**, which opens a prefilled issue with the faulting stack and the last log lines. Nothing is sent until you submit the issue. **TrueSweep → Show Logs in Finder** opens the log folder.

## Caches it understands

**Hugging Face hub** (any folder holding `models--*`): model folders show as `org/name` with the size of the blobs they use, blobs show the file name and model they belong to, and revisions show their branch or "detached". Deleting a model also deletes the blobs only it uses (including blobs shared only among several selected models) and updates `.refs` sidecars of shared ones. `tsweep <hub> --hf` prints the same as a table.

**bun, npm, uv, pnpm and pip caches**: every entry is checked against the lockfiles found under your home folder (`package-lock.json`, `pnpm-lock.yaml`, `bun.lock`, `yarn.lock`, `uv.lock`, `poetry.lock`; binary `bun.lockb` is skipped). The cache's column gets group rows on top:

| Group | Meaning | Deletable |
|---|---|---|
| Superseded versions | lockfiles pin other versions of these packages | yes |
| Unreferenced packages | no lockfile found mentions the package | yes |
| Metadata & build caches | registry metadata, sdists, git checkouts; refetched on demand | yes |
| Pinned by lockfiles | some project would download these again | no |

Selecting a group row opens its entries as the next column, sorted by real size, so you can check what goes before deleting it, or delete single entries from there.

Sizes are clone-aware: bun and uv clone cache entries into `node_modules` and venvs, so a "needed" 7 GB can free only a few hundred MB. Trashing a group moves its entries into one `TrueSweep cleanup <time>` folder first, so the Trash gets one item. Deleting npm entries also drops their `index-v5` lines. A pnpm v10 entry deletes its index file plus the content files no other package in the store uses; content shared between removed packages stays until `pnpm store prune`. The pnpm v11 store (SQLite index) is not read. pip wheels are named from the `.dist-info` folder inside each cached zip. The lockfile search takes about 30 s the first time; its result is saved in `~/Library/Caches/TrueSweep/lockfiles.txt` and refreshed in the background on later runs. `tsweep <cache> --pkg` prints the totals.

Only lockfiles on this Mac count. A project you keep elsewhere may download "unneeded" packages again.

The **Caches** toolbar menu lists the supported caches that exist on this Mac (honouring `HF_HOME`, `HF_HUB_CACHE`, `BUN_INSTALL_CACHE_DIR`, `npm_config_cache`, `UV_CACHE_DIR`, `PIP_CACHE_DIR`, `PNPM_HOME`). Picking one jumps there when the current scan covers it and scans it otherwise. `tsweep --caches` prints the same list.

## Live scanning

Like OmniDiskSweeper 1.9+, the browser opens as soon as a scan starts:

- Sizes grow and rows re-sort every 0.5 s. You can open folders while the scan runs.
- A spinner and grey size mark folders still being read. Bold means that subtree is done.
- Workers rotate between the scanned folder's subfolders, so every top-level folder gets a rough size early.
- During the scan, Real counts only unshared files. Hard-link and clone credits are added when the scan finishes, because they need every copy to have been seen.
- Delete buttons unlock when the scan finishes.

## Resource use

- 6 worker threads at `.utility` QoS (efficiency cores). `--threads` changes it for the CLI.
- Files under 1 MB are folded into one "N small files" row per folder. Hard-link/clone bookkeeping holds one entry per inode or clone id.
- Measured on a home folder with ~18M files / 2.6M folders: ~700 MB footprint, ~185% CPU.
- Never follows symlinks, never crosses onto another volume. "Whole Disk" scans `/System/Volumes/Data`.

## Delete actions

⌘-click or ⇧-click selects several rows in one column. The detail bar then shows their combined size, and Trash / Delete act on all of them. The combined Real is the sum of each item's Real; data shared only among the selected items is credited to their parent folder, so deleting them can free more. ⌘⌫ moves the selection to the Trash after a confirmation.

- **Move to Trash**: space is freed when the Trash is emptied.
- **Delete Now…**: permanent `removeItem`, with confirmation. Afterwards the app shows expected vs measured change in volume free space.

## Thanks, OmniDiskSweeper

TrueSweep copies its whole idea from [OmniDiskSweeper](https://www.omnigroup.com/more), which The Omni Group has given away for decades. If it ever saved you, support them by buying one of their apps.
