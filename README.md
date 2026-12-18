# Repo Monitor

A macOS menu bar app that shows how local Git repositories compare with
each remote, and syncs them without touching local work. 

## Install

```sh
brew tap emmaneugene/tap
brew trust --cask emmaneugene/tap/repo-monitor
brew install --cask repo-monitor
```

The app is not notarized yet, so macOS blocks the first launch. Allow it in
System Settings › Privacy & Security, or run
`xattr -dr com.apple.quarantine "/Applications/Repo Monitor.app"`.

## Features

- **Menu bar:** counts repositories that need attention: behind, conflicted,
  upstream gone, or failing to fetch. The popover shows Attention, Behind and
  Uncommitted, plus **Sync All**.
- **Window:** one sortable table: branch, upstream (`origin/main ↓4`), HEAD
  against each remote's default branch (`origin ✓  upstream ↑46 ↓313`; hover
  for details), clean or dirty, and last fetched. Filter by status, or
  search by name, path or branch.
- **Inspector:** remote status and fetch errors, incoming and outgoing
  commits, worktrees, submodules, policy and sync history.
- **Actions:** Sync, Open in Terminal, Open in Editor, Show in
  Finder, Copy Path, Open Remote in Browser. Double-click a row to open it in
  your terminal.
- **Adding:** choose several repositories at once in the Add panel, or drag
  them from Finder onto the window.
- **Background:** fetches on schedule and refreshes local status shortly after
  files change.

Reopen Repo Monitor to show its window.

## Sync

**Sync** fetches every remote (`git fetch --prune --tags`), then:

- **Checked-out branch:** if it tracks a remote branch and is behind, Repo Monitor
  runs `git merge --ff-only --no-autostash`. It skips a branch with unpushed
  commits, uncommitted changes to tracked files, or a Git operation in
  progress. Untracked files are fine; Git refuses to overwrite them.
- **Default branch, when you're on another branch:** Repo Monitor runs
  `git fetch . origin/main:main`. Git rejects non-fast-forwards and branches
  checked out in any worktree. Turn this off in Settings.
- Before merging, Repo Monitor checks the branch and commit again, clears
  `mergeOptions` (which could request `--squash`), turns off submodule
  recursion and passes `--no-overwrite-ignore` to protect ignored files such as
  `.env`.

The sync log explains every skip.

| Policy | What Repo Monitor does |
|---|---|
| Manual | Sync only when you ask. |
| Auto-Fetch (default) | Fetch on schedule; leave branches alone. |
| Auto-Sync | Sync on schedule. |

**Safety invariant:** Repo Monitor never switches branches, rebases, resets, stashes,
cleans or discards local work, and merges only with `--ff-only`. Every command
comes from the closed
[`GitCommand`](Packages/RepoMonitorCore/Sources/RepoMonitorCore/Git/GitCommand.swift) enum,
which takes no arbitrary arguments. Hooks still run, because Git LFS needs
`post-merge`.

Fetches never delete or move local refs. Repo Monitor turns off `pruneTags`, and
skips remotes whose fetch refspecs write outside `refs/remotes/`, except in
bare repositories without worktrees.

Scheduled fetches run every 15 minutes by default, staggered per repository.
They pause offline and on metered networks, wait 30 seconds after wake, and
run 4× less often in Low Power Mode. Failures back off exponentially, up to six
hours. After three authentication failures in a row, fetch by hand to resume.

## Configuration

`~/Library/Application Support/repo-monitor/config.json`. Repo Monitor reloads hand edits.
If the file is invalid, Repo Monitor reports it and saves nothing until it is fixed.
Only each repo's `path` is required:

```json
{
  "repos": [
    { "path": "~/src/linux", "policy": "autoSync" },
    { "path": "~/wkspc/repo-monitor" }
  ],
  "settings": {
    "fetchIntervalMinutes": 15,
    "maxConcurrentFetches": 4,
    "lowPower": "slowDown",
    "updateDefaultBranch": true,
    "terminalApp": "com.superlogical.rex",
    "editorApp": "dev.zed.Zed"
  }
}
```

`terminalApp` and `editorApp` are bundle IDs; pick them in Settings › Apps.
`sync-log.jsonl` beside `config.json` records fetches and syncs.

## Requirements

- macOS 14+
- Git 2.41+ (`for-each-ref --format=%(ahead-behind:...)`). Git 2.48+ creates
  `refs/remotes/<remote>/HEAD` on fetch, which Repo Monitor uses to find each
  remote's default branch.

## Build and run

```sh
xcodebuild -project repo-monitor.xcodeproj -scheme repo-monitor -derivedDataPath tmp/DerivedData build
open "tmp/DerivedData/Build/Products/Debug/Repo Monitor Dev.app"
```

Debug builds are **Repo Monitor Dev** (`com.emmaneugene.repo-monitor.dev`), with
their own config in `~/Library/Application Support/repo-monitor-dev`, so they run
beside an installed release.

Copy `Repo Monitor.app` to `/Applications` before turning on Launch at Login; the
login item uses the app's current path.

## CLI and tests

`repo-monitor-cli` shares the app's Git engine:

```sh
swift build --package-path Packages/RepoMonitorCore
cli=Packages/RepoMonitorCore/.build/debug/repo-monitor-cli
$cli status ~/code/*             # local status as JSON
$cli fetch --jobs 4 ~/code/*     # fetch every remote, then status
$cli sync ~/code/reference       # fast-forward if safe (no fetch)
$cli monitor --support-dir DIR   # run the app engine on DIR/config.json
```

`scripts/e2e.sh` tests detached HEAD, conflicts, worktrees, submodules, bare
and shallow clones, gone upstreams, tag conflicts, unreachable and 401 remotes,
every sync rule, and scheduling. Results go to `tmp/e2e/`.

## How Repo Monitor runs Git

- Git and its environment come from your login shell, so Homebrew Git,
  credential helpers and SSH agents work as in a terminal.
- Every call sets `GIT_TERMINAL_PROMPT=0`, `GIT_OPTIONAL_LOCKS=0` and
  `LC_ALL=C`, and closes stdin.
- Fetches add `credential.interactive=never`, and `ssh -o BatchMode=yes`
  unless you set `core.sshCommand` or `GIT_SSH_COMMAND`.
- Each child leads its own process group; a timeout ends the group, `ssh`
  included.
- Bare repositories get `--git-dir`, which `safe.bareRepository=explicit`
  requires.

## Layout

```
App/                      SwiftUI: menu bar, window, inspector, settings
repo-monitor.xcodeproj           Xcode project linked to RepoMonitorCore
Packages/RepoMonitorCore/
  Sources/RepoMonitorCore/      Git runner, parsers, inspector, fetcher, safe sync,
                          config, Monitor (the app's live model)
  Sources/repo-monitor-cli/      command-line interface
design/icon.svg           app icon source; scripts/make-icon.sh renders it
scripts/release.sh        universal build and zip; --publish releases and writes the cask
scripts/e2e.sh            end-to-end tests; results in tmp/e2e/
```
