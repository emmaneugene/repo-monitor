#!/usr/bin/env bash
# Builds fixture repositories covering repo-monitor's edge cases, runs `repo-monitor-cli fetch`
# against them, and checks the JSON report.
# Artifacts in tmp/e2e/: report.json (fetch), sync.json and sync-noupdate.json
# (safe sync), monitor.json (the app engine),
# results.txt (checks).
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/tmp/e2e"
fx="$out/fixtures"
rm -rf "$out"
mkdir -p "$fx/remotes" "$fx/repos"

swift build --package-path "$root/Packages/RepoMonitorCore" >/dev/null
cli="$root/Packages/RepoMonitorCore/.build/debug/repo-monitor-cli"

# Fixture construction uses an isolated config so signing, hooks and
# defaults on this Mac cannot change the fixtures. The CLI run below uses
# the real config, as the app does.
cat >"$fx/gitconfig" <<'EOF'
[user]
	name = repo-monitor e2e
	email = e2e@repo-monitor.invalid
[init]
	defaultBranch = main
[commit]
	gpgsign = false
[tag]
	gpgsign = false
[protocol "file"]
	allow = always
[advice]
	detachedHead = false
EOF
fgit() { GIT_CONFIG_GLOBAL="$fx/gitconfig" GIT_CONFIG_NOSYSTEM=1 git "$@"; }
commit() { echo "$2" >>"$1/README"; fgit -C "$1" add README; fgit -C "$1" commit -qm "$2"; }
clone() { fgit clone -q "$fx/remotes/origin.git" "$fx/repos/$1"; fgit -C "$fx/repos/$1" remote add upstream "$fx/remotes/upstream.git"; }

# upstream: A, A2 (tag v1 at A) -> forked as origin -> upstream gains B, C.
fgit init -q "$fx/seed"
commit "$fx/seed" A; fgit -C "$fx/seed" tag v1; commit "$fx/seed" A2
fgit clone -q --bare "$fx/seed" "$fx/remotes/upstream.git"
fgit clone -q --bare "$fx/remotes/upstream.git" "$fx/remotes/origin.git"
fgit -C "$fx/seed" remote add up "$fx/remotes/upstream.git"
commit "$fx/seed" B; commit "$fx/seed" C; fgit -C "$fx/seed" push -q up main

clone clean

clone behind; fgit -C "$fx/repos/behind" reset -q --hard HEAD~1

clone diverged; fgit -C "$fx/repos/diverged" reset -q --hard HEAD~1; commit "$fx/repos/diverged" local

clone dirty
d="$fx/repos/dirty"
echo stashed >>"$d/README"; fgit -C "$d" stash -q
echo staged >"$d/staged.txt"; fgit -C "$d" add staged.txt
echo modified >>"$d/README"
echo untracked >"$d/untracked.txt"

clone conflict
c="$fx/repos/conflict"
fgit -C "$c" switch -qc side; commit "$c" side
fgit -C "$c" switch -q main; commit "$c" mainline
fgit -C "$c" merge -q side >/dev/null 2>&1 || true

clone detached; fgit -C "$fx/repos/detached" switch -q --detach HEAD~1

clone gone
fgit -C "$fx/repos/gone" switch -qc feature
fgit -C "$fx/repos/gone" push -qu origin feature 2>/dev/null
fgit -C "$fx/repos/gone" push -q origin --delete feature 2>/dev/null

clone wt-main; fgit -C "$fx/repos/wt-main" worktree add -q -b linked "$fx/repos/wt-linked"

clone super
fgit -C "$fx/repos/super" submodule -q add "$fx/remotes/origin.git" sub
fgit -C "$fx/repos/super" commit -qm "add sub"
echo inside >>"$fx/repos/super/sub/README"

fgit clone -q --bare "$fx/remotes/origin.git" "$fx/repos/bare.git"
fgit init -q "$fx/repos/unborn"
fgit clone -q --depth 1 "file://$fx/remotes/origin.git" "$fx/repos/shallow"

clone tagclash; fgit -C "$fx/repos/tagclash" tag -f v1 HEAD >/dev/null

# pruneTags config would delete local tags the remote lacks.
clone tags
fgit -C "$fx/repos/tags" config fetch.pruneTags true
fgit -C "$fx/repos/tags" config remote.upstream.pruneTags true
fgit -C "$fx/repos/tags" tag local-release

# A refspec writing tags, with --prune, deletes local-only tags.
clone tagspec
fgit -C "$fx/repos/tagspec" config --add remote.origin.fetch '+refs/tags/*:refs/tags/*'
fgit -C "$fx/repos/tagspec" tag local-only

# A bare repository with a linked worktree is not a mirror: a refspec
# writing local branches would delete the worktree's unpushed branch.
fgit clone -q --bare "$fx/remotes/origin.git" "$fx/repos/bare-wt.git"
fgit --git-dir="$fx/repos/bare-wt.git" worktree add -q "$fx/bare-wt-main" main
fgit -C "$fx/bare-wt-main" switch -qc local-feat; commit "$fx/bare-wt-main" wip; fgit -C "$fx/bare-wt-main" switch -q main
fgit --git-dir="$fx/repos/bare-wt.git" config remote.origin.fetch '+refs/heads/*:refs/heads/*'

# A fetch refspec that writes local branches would force main back to
# origin/main and drop its local commit.
clone refspec
r="$fx/repos/refspec"
commit "$r" local-only; fgit -C "$r" switch -qc work
fgit -C "$r" config --add remote.origin.fetch '+refs/heads/*:refs/heads/*'
refspec_main=$(git -C "$r" rev-parse main)

# Remotes that fail in distinct ways. The HTTP server answers 401 to
# everything, which exercises the "never prompt" path.
python3 - "$out/auth-port" <<'EOF' &
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(401); self.send_header("WWW-Authenticate", 'Basic realm="e2e"')
        self.send_header("Content-Length", "0"); self.end_headers()
    def log_message(self, *args): pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_port))
s.serve_forever()
EOF
server=$!
trap 'kill $server 2>/dev/null' EXIT
for _ in $(seq 50); do [ -s "$out/auth-port" ] && break; sleep 0.1; done
clone broken
b="$fx/repos/broken"
fgit -C "$b" remote add missing /nonexistent/repo-monitor-e2e.git
fgit -C "$b" remote add nohost ssh://git@nonexistent.invalid/x.git
fgit -C "$b" remote add auth "http://127.0.0.1:$(cat "$out/auth-port")/x.git"
fgit -C "$b" remote add refused http://127.0.0.1:1/x.git

started=$(date +%s)
"$cli" fetch "$fx"/repos/* >"$out/report.json"
elapsed=$(( $(date +%s) - started ))

pass=0; fail=0
check_in() {
    local repo=$1 description=$2 expr=$3
    if jq -e --arg p "$fx/$repo" ".repos[] | select(.input == \$p) | $expr" "$out/$report" >/dev/null; then
        echo "PASS  $repo: $description"; pass=$((pass + 1))
    else
        echo "FAIL  $repo: $description"; fail=$((fail + 1))
    fi
}
outcome() { echo "(.fetch[] | select(.remote == \"$1\") | .outcome)"; }
state='.snapshot.checkout.workingTree.state'
remote() { echo "(.snapshot.remotes[] | select(.name == \"$1\") | .defaultBranch.known.comparison)"; }

exec > >(tee "$out/results.txt")
report=report.json
{
check() { check_in "repos/$1" "$2" "$3"; }
check clean "on main, even with origin/main" "$state.upstream.tracking == {ref: \"origin/main\", counts: {ahead: 0, behind: 0}}"
check clean "clean working tree" "$state.changes == {staged: 0, modified: 0, untracked: 0, conflicted: 0, submodules: 0}"
check clean "fetch creates upstream/HEAD; HEAD behind upstream/main by 2" "$(remote upstream) == {ref: \"refs/remotes/upstream/main\", head: {ahead: 0, behind: 2}, localBranch: {name: \"main\", counts: {ahead: 0, behind: 2}, tracksRemoteDefault: false}}"
check clean "local main tracks origin's default" "$(remote origin).localBranch.tracksRemoteDefault == true"
check clean "both remotes fetched" "[.fetch[].outcome | has(\"fetched\")] == [true, true]"
check behind "behind origin/main by 1" "$state.upstream.tracking.counts == {ahead: 0, behind: 1}"
check diverged "ahead 1, behind 1" "$state.upstream.tracking.counts == {ahead: 1, behind: 1}"
check dirty "staged 1, modified 1, untracked 1" "$state.changes == {staged: 1, modified: 1, untracked: 1, conflicted: 0, submodules: 0}"
check dirty "stash count 1" "$state.stashCount == 1"
check conflict "1 conflicted path, merge in progress" "$state.changes.conflicted == 1 and $state.operation == \"merge\""
check detached "detached HEAD" "$state.head | has(\"detached\")"
check detached "detached HEAD compared with each remote default" "$(remote origin).head == {ahead: 0, behind: 1} and $(remote upstream).head == {ahead: 0, behind: 3}"
check gone "upstream deleted on remote" "$state.upstream == {gone: {ref: \"origin/feature\"}}"
check wt-main "lists both worktrees" "[.snapshot.worktrees[].head] == [{branch: {_0: \"main\"}}, {branch: {_0: \"linked\"}}]"
check wt-linked "linked worktree shares the common dir" "(.snapshot.gitDir | test(\"/worktrees/\")) and (.snapshot.commonDir | endswith(\"wt-main/.git\"))"
check super "modified submodule counted" "$state.changes.submodules == 1"
check bare.git "bare repository" ".snapshot.checkout == \"bare\" or (.snapshot.checkout | has(\"bare\"))"
check unborn "unborn branch, no remotes" "$state.head == {unborn: {name: \"main\"}} and .snapshot.remotes == []"
check shallow "shallow clone flagged" ".snapshot.isShallow == true"
check tagclash "tag clash is a warning, not a failure" "$(outcome origin).fetchedWithWarning.warning.kind == \"tagConflict\""
check broken "missing path -> repositoryNotFound" "$(outcome missing).failed.problem.kind == \"repositoryNotFound\""
check broken "unresolvable ssh host -> unreachable" "$(outcome nohost).failed.problem.kind == \"unreachable\""
check broken "HTTP 401 -> authentication, no prompt" "$(outcome auth).failed.problem.kind == \"authentication\""
check broken "refused port -> unreachable" "$(outcome refused).failed.problem.kind == \"unreachable\""
check refspec "refspec writing local branches: origin skipped" "$(outcome origin).failed.problem.kind == \"unsafeRefspec\""
check tagspec "refspec writing tags: origin skipped" "$(outcome origin).failed.problem.kind == \"unsafeRefspec\""
check bare-wt.git "bare repo with a worktree: unsafe refspec skipped" "$(outcome origin).failed.problem.kind == \"unsafeRefspec\""
check broken "good remotes still fetched" "$(outcome origin) | has(\"fetched\")"
if git -C "$fx/repos/tags" rev-parse -q --verify refs/tags/local-release >/dev/null; then
    echo "PASS  tags: local-only tag survives fetch despite pruneTags config"; pass=$((pass + 1))
else
    echo "FAIL  tags: local-only tag survives fetch despite pruneTags config"; fail=$((fail + 1))
fi
if git -C "$fx/repos/tagspec" rev-parse -q --verify refs/tags/local-only >/dev/null; then
    echo "PASS  tagspec: local-only tag survives"; pass=$((pass + 1))
else
    echo "FAIL  tagspec: local-only tag survives"; fail=$((fail + 1))
fi
if git --git-dir="$fx/repos/bare-wt.git" rev-parse -q --verify refs/heads/local-feat >/dev/null; then
    echo "PASS  bare-wt: worktree's local branch survives"; pass=$((pass + 1))
else
    echo "FAIL  bare-wt: worktree's local branch survives"; fail=$((fail + 1))
fi
if [ "$(git -C "$fx/repos/refspec" rev-parse main)" = "$refspec_main" ]; then
    echo "PASS  refspec: local main keeps its local commit"; pass=$((pass + 1))
else
    echo "FAIL  refspec: local main keeps its local commit"; fail=$((fail + 1))
fi
if jq -e '.git | keys == ["gitPath", "source", "version"]' "$out/report.json" >/dev/null; then
    echo "PASS  report: environment not serialized"; pass=$((pass + 1))
else
    echo "FAIL  report: environment not serialized"; fail=$((fail + 1))
fi
if [ "$elapsed" -lt 60 ]; then
    echo "PASS  run: finished in ${elapsed}s (no hang)"; pass=$((pass + 1))
else
    echo "FAIL  run: took ${elapsed}s"; fail=$((fail + 1))
fi
}

# Sync. origin gains a commit adding incoming.txt; each fixture is
# cloned at that commit, then set up one step behind it.
commit_file() { echo "$3" >"$1/$2"; fgit -C "$1" add "$2"; fgit -C "$1" commit -qm "$3"; }
fgit clone -q "$fx/remotes/origin.git" "$fx/pusher"
commit_file "$fx/pusher" incoming.txt incoming; fgit -C "$fx/pusher" push -q origin main
behind_clone() { fgit clone -q "$fx/remotes/origin.git" "$fx/sync/$1"; fgit -C "$fx/sync/$1" reset -q --hard HEAD~1; }
mkdir -p "$fx/sync"
behind_clone ff
behind_clone ff-untracked; echo mine >"$fx/sync/ff-untracked/notes.txt"
behind_clone ff-collide; echo mine >"$fx/sync/ff-collide/incoming.txt"
behind_clone ff-ignored; echo incoming.txt >>"$fx/sync/ff-ignored/.git/info/exclude"; echo precious >"$fx/sync/ff-ignored/incoming.txt"
behind_clone ff-squash; fgit -C "$fx/sync/ff-squash" config branch.main.mergeOptions --squash
behind_clone ff-dirty; echo dirty >>"$fx/sync/ff-dirty/README"
behind_clone ff-ahead; commit "$fx/sync/ff-ahead" local
behind_clone ff-conflict; s="$fx/sync/ff-conflict"; fgit -C "$s" switch -qc side; commit "$s" side; fgit -C "$s" switch -q main; commit "$s" other; fgit -C "$s" merge -q side >/dev/null 2>&1 || true
behind_clone branch; fgit -C "$fx/sync/branch" switch -qc feature; echo wip >>"$fx/sync/branch/README"
behind_clone branch-wt; fgit -C "$fx/sync/branch-wt" switch -qc feature; fgit -C "$fx/sync/branch-wt" worktree add -q "$fx/sync/branch-wt-main" main
behind_clone noupdate; fgit -C "$fx/sync/noupdate" switch -qc feature
behind_clone detached; fgit -C "$fx/sync/detached" switch -q --detach HEAD

# A feature branch tracking origin/feature, which gained a commit. The
# clone is fetched by hand because `repo-monitor-cli sync` does not fetch.
fgit clone -q "$fx/remotes/origin.git" "$fx/sync/feature"
fgit -C "$fx/sync/feature" switch -qc feature; fgit -C "$fx/sync/feature" push -qu origin feature 2>/dev/null
fgit clone -q "$fx/remotes/origin.git" "$fx/sync/diverged"
fgit -C "$fx/sync/diverged" switch -q --track origin/feature; commit "$fx/sync/diverged" mine
fgit -C "$fx/pusher" fetch -q origin; fgit -C "$fx/pusher" switch -q --track origin/feature
commit_file "$fx/pusher" feature.txt feature-work; fgit -C "$fx/pusher" push -q origin feature; fgit -C "$fx/pusher" switch -q main
fgit -C "$fx/sync/feature" fetch -q origin; fgit -C "$fx/sync/diverged" fetch -q origin
origin_feature=$(git --git-dir="$fx/remotes/origin.git" rev-parse feature)
head_of() { git -C "$fx/sync/$1" rev-parse "$2"; }
origin_main=$(git --git-dir="$fx/remotes/origin.git" rev-parse main)
before_collide=$(head_of ff-collide HEAD)

"$cli" sync "$fx"/sync/ff* "$fx/sync/branch" "$fx/sync/branch-wt" "$fx/sync/detached" "$fx/sync/feature" "$fx/sync/diverged" >"$out/sync.json"
"$cli" sync --no-update-default-branch "$fx/sync/noupdate" >"$out/sync-noupdate.json"

{
check() { check_in "sync/$1" "$2" "$3"; }
steps() { echo "[.sync.steps[].step] == $1"; }
applied='(.sync.steps[0].outcome | has("applied"))'
failed='(.sync.steps[0].outcome | has("failed"))'
report=sync.json
check ff "clean default branch fast-forwarded" "$(steps '[{fastForward: {branch: "main", fromOid: .sync.steps[0].step.fastForward.fromOid, toRef: "refs/remotes/origin/main"}}]') and $applied and $state.upstream.tracking.counts == {ahead: 0, behind: 0}"
check ff-untracked "untracked files do not block a fast-forward" "$applied and $state.changes.untracked == 1"
check ff-collide "untracked file in the way: git refuses, nothing changes" "$failed and $state.head.branch.oid == \"$before_collide\""
check ff-ignored "ignored file in the way: refused, file kept" "$failed"
check ff-squash "branch mergeOptions=--squash cannot turn it into a squash" "$applied and $state.upstream.tracking.counts.behind == 0 and $state.changes.staged == 0"
check ff-dirty "modified tracked file blocks it" "$(steps '[{skip: {branch: "main", reason: "uncommittedChanges"}}]') and $state.changes.modified == 1"
check ff-ahead "local commits block it" "$(steps '[{skip: {branch: "main", reason: "localCommits"}}]')"
check ff-conflict "merge in progress blocks it" "(.sync.steps[0].step.skip.reason | IN(\"localCommits\", \"operationInProgress\"))"
check feature "checked-out feature branch fast-forwarded to its upstream" ".sync.steps[0].step.fastForward.toRef == \"refs/remotes/origin/feature\" and $applied and $state.head.branch.oid == \"$origin_feature\" and (.sync.steps | length) == 1"
check diverged "diverged feature branch skipped, nothing changes" "$(steps '[{skip: {branch: "feature", reason: "localCommits"}}]') and $state.upstream.tracking.counts == {ahead: 1, behind: 1}"
check branch "no upstream: skipped; main moves, HEAD and files stay" "$(steps '[{skip: {branch: "feature", reason: "noRemoteUpstream"}}, {updateBranch: {branch: "main", toRef: "refs/remotes/origin/main"}}]') and (.sync.steps[1].outcome | has(\"applied\")) and $state.head.branch.name == \"feature\" and $state.changes.modified == 1"
check branch-wt "main checked out in another worktree is left alone" ".sync.steps[1].step == {skip: {branch: \"main\", reason: \"checkedOutInAnotherWorktree\"}}"
check detached "detached HEAD: skipped; main moves" "$(steps '[{skip: {reason: "detachedHead"}}, {updateBranch: {branch: "main", toRef: "refs/remotes/origin/main"}}]')"
report=sync-noupdate.json
check noupdate "updateDefaultBranch off: main left alone" "$(steps '[{skip: {branch: "feature", reason: "noRemoteUpstream"}}]')"
}
if [ "$(cat "$fx/sync/ff-ignored/incoming.txt")" = "precious" ]; then
    echo "PASS  sync: ignored file content untouched"; pass=$((pass + 1))
else
    echo "FAIL  sync: ignored file content untouched"; fail=$((fail + 1))
fi
if [ "$(head_of branch main)" = "$origin_main" ] && [ "$(head_of branch-wt main)" != "$origin_main" ]; then
    echo "PASS  sync: branch refs match expectations"; pass=$((pass + 1))
else
    echo "FAIL  sync: branch refs match expectations"; fail=$((fail + 1))
fi

# The app engine: policies on a schedule and live refresh from file
# events, through Monitor with a real config.
mon="$fx/mon"; support="$out/monitor-support"
mkdir -p "$mon" "$support"
for name in a b c; do fgit clone -q "$fx/remotes/origin.git" "$mon/$name"; done
commit_file "$fx/pusher" later.txt later; fgit -C "$fx/pusher" push -q origin main
cat >"$support/config.json" <<EOF
{
  "repos": [
    { "path": "$mon/a", "policy": "autoSync" },
    { "path": "$mon/b" },
    { "path": "$mon/c", "policy": "manual", "tags": ["Pinned"] }
  ]
}
EOF
"$cli" monitor --support-dir "$support" --seconds 14 --scheduled-pass >"$out/monitor.json" &
monitor_pid=$!
sleep 2
echo scratch >"$mon/c/scratch.txt"
wait $monitor_pid
mcheck() {
    if jq -e --arg p "$mon/$1" ".rows[] | select(.path == \$p) | $3" "$out/monitor.json" >/dev/null; then
        echo "PASS  monitor/$1: $2"; pass=$((pass + 1))
    else
        echo "FAIL  monitor/$1: $2"; fail=$((fail + 1))
    fi
}
mcheck a "auto-sync: fetched and fast-forwarded" '.fetched and .behind == 0 and .sync[0].fastForward.branch == "main"'
mcheck b "default policy is auto-fetch: fetched, left behind" '.fetched and .behind == 1 and .sync == null and .policy == "autoFetch"'
mcheck c "manual: not fetched" '.fetched == false and .policy == "manual"'
mcheck c "file event refreshed status (untracked file appeared)" '.untracked == 1 and .dirty'
mcheck c "tags from config" '.tags == ["Pinned"]'
if jq -e '[.log[] | select(.action == "fastForward" and .level == "info")] | length == 1' "$out/monitor.json" >/dev/null; then
    echo "PASS  monitor: sync log records the fast-forward"; pass=$((pass + 1))
else
    echo "FAIL  monitor: sync log records the fast-forward"; fail=$((fail + 1))
fi

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
