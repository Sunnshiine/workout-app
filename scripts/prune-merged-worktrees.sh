#!/usr/bin/env bash
# Remove git worktrees whose pull request has merged or closed, together with
# their local branches, idle lanes through scripts/lane.sh, DerivedData whose
# checkout is gone, and under --legacy-sims the pre-Simlock simulators. Dry run
# by default; --apply is the only thing that deletes.
#
# The repo squash-merges, so `git branch --merged` never matches a landed
# branch. Every branch is resolved through its PR state instead, in one batched
# `gh` call per run.
#
# Usage: prune-merged-worktrees.sh [--apply] [--repo <path>] [--no-size] [--lane-idle-days N] [--legacy-sims]
set -uo pipefail

apply=no
repo=""
want_size=yes
lane_idle_days=3
legacy_sims=no

usage() {
    cat <<'USAGE'
prune-merged-worktrees.sh [--apply] [--repo <path>] [--no-size] [--lane-idle-days N] [--legacy-sims]

Lists every git worktree whose PR has merged or closed and which holds no work
that removal would lose, every idle lane, and the DerivedData of checkouts that
are gone. Prints the plan and exits without changing anything.

  --apply               remove everything listed, and the worktrees' local branches
  --repo <path>         operate on this repository (default: the repo containing $PWD)
  --no-size             skip the du pass, which dominates the runtime on large trees
  --lane-idle-days N    days without activity before a lane is removed (default 3)
  --legacy-sims         also list the simulators workout-app made before Simlock

Size is logical size per worktree, so content shared between worktrees by a
hardlink or an APFS clone is counted once in each.

A worktree on a branch is removed only when every one of these holds:
  it is not the primary checkout and not the one this script runs from
  it has no uncommitted changes and no untracked files
  its branch has a pull request, and that PR is MERGED or CLOSED
  it has no commits the PR never received

A detached worktree directly under <primary>/.claude/worktrees/ is a lane named
by its directory. Its verdict and reason come from
<primary>/scripts/lane.sh assess <name> N, and --apply removes it with
lane.sh down --if-idle N <name>, which re-checks, saves its work to the lane's
evidence dir, and deletes its DerivedData too. A lane that stopped
being idle since the scan prints SKIPPED. A directory there whose name is not
a lane name (lane.sh --help) is kept for removal by hand. Any other detached
HEAD is kept. Idle counts days, not whether the work is finished, so a program
paused past N days loses its clean lanes; lane.sh up <name> <commit> makes one
again, and what down saved stays in the lane's evidence dir.

A WorkoutTracker-* DerivedData folder is removed when the checkout its info.plist
names is gone, or is a worktree this run removes. A gone checkout counts only
inside the primary checkout or beside a worktree git lists, and only while the
directory that held it exists, so an unmounted volume removes nothing. A folder
without a readable info.plist is kept. --apply checks again after the worktrees
go, so a SKIPPED worktree keeps its build.

--legacy-sims lists workout-lane-* and workout-template-v* simulators, and
sheet-tab-lane while WorkoutTracker is the only app on it. One is removed when it
is Shutdown and was last used 30 or more days ago. Its size is what simctl
reports. Clones share blocks, so deleting them can free less.

An unresolvable fact keeps the worktree. Nothing unknown is ever removed.

A stash is invisible to the cleanliness check. It survives removal, because
refs/stash lives in the common directory, but the branch it was made against
does not, so pop it before pruning.
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --apply) apply=yes ;;
        --no-size) want_size=no ;;
        --legacy-sims) legacy_sims=yes ;;
        --lane-idle-days) shift; lane_idle_days="${1:-}"
            case "$lane_idle_days" in ''|*[!0-9]*) echo "--lane-idle-days needs a whole number of days" >&2; exit 2 ;; esac ;;
        --repo) shift; repo="${1:-}"; [ -z "$repo" ] && { echo "--repo needs a path" >&2; exit 2; } ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

# cd alone does not stop these from redirecting every git call, including the
# two that delete. This script is run by agents from inside worktrees, which is
# exactly where they leak.
unset GIT_DIR GIT_WORK_TREE

# Both resolved before the cd below, because afterwards "here" means the target
# repo and the guard would stop protecting the caller. An agent runs this from
# inside its own worktree with --repo pointing at the primary checkout, and
# that is exactly the invocation that would otherwise delete the agent.
caller_tree=$(git rev-parse --show-toplevel 2>/dev/null)
script_tree=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && git rev-parse --show-toplevel 2>/dev/null)
# shellcheck source=scripts/prune-worktree-facts.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/prune-worktree-facts.sh" || exit 2
# shellcheck source=scripts/prune-orphans.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/prune-orphans.sh" || exit 2

if [ -z "$repo" ]; then
    repo=$(git rev-parse --show-toplevel 2>/dev/null)
fi
[ -z "$repo" ] && { echo "not in a git repository; pass --repo <path>" >&2; exit 2; }
cd "$repo" || exit 2

# The primary checkout holds .git as a real directory; every linked worktree
# points into it. Deriving it this way does not depend on list ordering.
primary=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")
lane_sh="$primary/scripts/lane.sh"

# True for the main working tree of any repository, including a submodule or a
# --separate-git-dir checkout, where the dirname above resolves to neither.
is_main_working_tree() {
    local d c
    d=$(git -C "$1" rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 1
    c=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
    [ "$d" = "$c" ]
}

# GNU and BSD spell epoch-to-date differently; pick once.
if date -u -d @0 +%Y-%m-%d >/dev/null 2>&1; then
    ymd() { date -u -d "@$1" +%Y-%m-%d; }
else
    ymd() { date -u -r "$1" +%Y-%m-%d; }
fi

work=$(mktemp -d) || exit 3
trap 'rm -rf "$work"' EXIT
prmap="$work/prmap.tsv"
rows="$work/rows.tsv"
: >"$prmap"
: >"$rows"

# One batched call. 178 PRs in this repo fit well inside the limit, and a
# per-branch lookup would be one request per worktree. No cache: a stale entry
# could report a reopened PR as merged, and that error deletes.
pr_lookup_note="one batched gh pr list call"
pr_lookup_ok=no
if ! command -v gh >/dev/null 2>&1; then
    echo "warn: gh not found; every worktree will be kept for want of a PR state" >&2
    pr_lookup_note="gh unavailable"
elif ! command -v jq >/dev/null 2>&1; then
    echo "warn: jq not found; every worktree will be kept for want of a PR state" >&2
    pr_lookup_note="jq unavailable"
else
    pr_limit=1000
    if pr_json=$(gh pr list --state all --limit "$pr_limit" \
            --json number,state,headRefName,headRefOid,isCrossRepository 2>"$work/gh.err"); then
        # One row per branch. A branch name can carry several PRs here, seven
        # do today, so the choice is made rather than left to gh's ordering: an
        # OPEN PR wins because open always means keep, and otherwise the
        # highest number wins as the most recent. Picking a stale MERGED row
        # over a live OPEN one would remove a worktree someone is using, and
        # the head-OID check cannot catch it while the upstream ref resolves.
        printf '%s' "$pr_json" \
            | jq -r 'map(select(.isCrossRepository | not))
                     | group_by(.headRefName)
                     | map((map(select(.state == "OPEN")) | first)
                           // (sort_by(.number) | last))
                     | .[] | [.headRefName, .number, .state, .headRefOid] | @tsv' >"$prmap"
        pr_count=$(wc -l <"$prmap" | tr -d ' ')
        pr_total=$(printf '%s' "$pr_json" | jq 'length')
        pr_lookup_note="one batched gh pr list call, $pr_total PRs over $pr_count branches"
        pr_lookup_ok=yes
        # The limit counts PRs, so the deduped branch count cannot detect it.
        if [ "$pr_total" -ge "$pr_limit" ]; then
            echo "warn: gh returned $pr_total PRs at the limit of $pr_limit; older branches may be missing and will be kept" >&2
        fi
    else
        echo "warn: gh pr list failed; every worktree will be kept: $(cat "$work/gh.err")" >&2
        pr_lookup_note="gh pr list failed"
    fi
fi

now=$(date +%s)

while IFS= read -r -d '' wt && IFS= read -r -d '' branch \
   && IFS= read -r -d '' head && IFS= read -r -d '' state; do

    pr_num="-"; pr_state="-"; pr_oid=""
    dirty="-"; remote="-"; size="-"; touched="-"
    verdict=keep; reason=""

    if [ "$wt" = "$primary" ] || is_main_working_tree "$wt"; then
        reason="primary checkout"
    elif [ -n "$caller_tree" ] && [ "$wt" = "$caller_tree" ]; then
        reason="this script was run from it"
    elif [ -n "$script_tree" ] && [ "$wt" = "$script_tree" ]; then
        reason="this script lives in it"
    elif [ "$state" = prunable ]; then
        reason="worktree directory is gone; pruning administrative files is not this script's job"
    elif [ "$state" = locked ]; then
        reason="locked; a lock is a human saying do not touch this"
    fi

    if [ -z "$reason" ]; then
        if [ "$want_size" = yes ] && s=$(du -sh "$wt" 2>/dev/null); then
            size=$(printf '%s\n' "$s" | awk '{print $1}')
        fi
        # The commit date, not a file mtime. An index mtime moves when git
        # merely reads the tree, including this script's own status call below.
        if head_ts=$(git -C "$wt" log -1 --format=%ct HEAD 2>/dev/null) \
           && [ -n "$head_ts" ]; then
            touched="$(ymd "$head_ts") ($(( (now - head_ts) / 86400 ))d)"
        fi

        if porcelain=$(git -C "$wt" status --porcelain --ignore-submodules=none 2>/dev/null); then
            tracked=$(printf '%s\n' "$porcelain" | grep -cv '^??' || true)
            untracked=$(printf '%s\n' "$porcelain" | grep -c '^??' || true)
            if [ -z "$porcelain" ]; then dirty=clean
            elif [ "$tracked" -gt 0 ]; then dirty="modified:$tracked"
            else dirty="untracked:$untracked"
            fi
        else
            dirty=unknown
        fi

        if [ -z "$branch" ]; then
            remote=detached
        else
            pr_num=$(pr_field "$branch" 2)
            pr_state=$(pr_field "$branch" 3)
            pr_oid=$(pr_field "$branch" 4)
            # "none" is a fact about the branch. "unknown" means the lookup
            # never answered, and the two must not read alike in the table.
            if [ -z "$pr_num" ]; then
                pr_num="-"
                if [ "$pr_lookup_ok" = yes ]; then pr_state=none; else pr_state=unknown; fi
            fi

            remote=$(compute_remote "$wt" "$pr_oid")
        fi

        # Ordered decision table. First match wins, and every rule that cannot
        # establish a fact resolves to keep.
        if [ "$remote" = detached ] && [ "$(dirname "$wt")" != "$primary/.claude/worktrees" ]; then
            reason="detached HEAD: no branch resolves to a PR, and no ref would survive removal"
        elif [ "$remote" = detached ]; then
            pr_state=lane
            if ! [[ $(basename "$wt") =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then
                reason="detached under .claude/worktrees, but '$(basename "$wt")' is not a lane name; remove it by hand"
            elif [ ! -x "$lane_sh" ]; then
                reason="lane, but $lane_sh is missing to assess it"
            elif ! assessed=$("$lane_sh" assess "$(basename "$wt")" "$lane_idle_days" 2>"$work/assess.err"); then
                reason="lane.sh assess failed: $(head -1 "$work/assess.err")"
            else
                IFS=$'\t' read -r lane_verdict lane_reason <<<"$assessed"
                case "$lane_verdict" in
                    keep|remove) verdict=$lane_verdict; reason="lane $lane_reason" ;;
                    *) reason="lane.sh assess printed: $assessed" ;;
                esac
            fi
        elif [ "$dirty" = unknown ]; then
            reason="could not read the working tree status"
        elif [ "$dirty" != clean ]; then
            reason="uncommitted changes ($dirty)"
        elif [ "$pr_state" = unknown ]; then
            reason="PR state unavailable: $pr_lookup_note"
        elif [ "$pr_state" = none ]; then
            reason="no pull request for $branch"
        elif [ "$pr_state" = OPEN ]; then
            reason="PR #$pr_num is open"
        elif ! remote_is_safe "$remote"; then
            # Must stay above the MERGED/CLOSED rule. A merged PR says the
            # branch landed, not that this worktree holds nothing newer.
            reason="commits the PR never received ($remote)"
        elif [ "$pr_state" = MERGED ]; then
            verdict=remove
            reason="PR #$pr_num MERGED"
        elif [ "$pr_state" = CLOSED ]; then
            # A merged PR puts the content on main. A closed one puts it
            # nowhere, so the branch on the remote is the only durable copy and
            # `git branch -D` below would leave none.
            # The full ref, so a branch named like an option cannot be read
            # as one and a partial name cannot match a different branch. A
            # failed lookup, offline included, leaves the worktree alone.
            if git ls-remote --exit-code --heads origin "refs/heads/$branch" >/dev/null 2>&1; then
                verdict=remove
                reason="PR #$pr_num CLOSED, branch still on origin"
            else
                reason="PR #$pr_num CLOSED and origin no longer has the branch; these commits landed nowhere"
            fi
        else
            reason="unrecognised PR state $pr_state"
        fi
    fi

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$verdict" "${branch:--}" "$pr_num" "$pr_state" "$size" "$touched" \
        "$remote" "${dirty:--}" "$reason" "$wt" "$head" "$pr_oid" >>"$rows"
done < <(parse_worktrees)

# A worktree nested inside a candidate is deleted with it. `.claude/worktrees/`
# is gitignored here, so neither `git status` nor git's own refusal sees it.
nested="$work/rows.nested.tsv"
awk -F '\t' -v OFS='\t' '
    NR == FNR { path[FNR] = $10; n = FNR; next }
    $1 == "remove" {
        for (i = 1; i <= n; i++) {
            if (index(path[i], $10 "/") == 1) {
                $1 = "keep"
                $9 = "contains the worktree " path[i] ", which removal would delete"
                break
            }
        }
    }
    { print }
' "$rows" "$rows" >"$nested" && mv "$nested" "$rows"

scan_orphans

align() { awk -F '\t' '{ for (i=1;i<=NF;i++) { c[NR,i]=$i; if (length($i)>w[i]) w[i]=length($i) } n=NF>n?NF:n }
    END { for (r=1;r<=NR;r++) { line=""; for (i=1;i<=n;i++) { v=c[r,i]; line=line sprintf("%-*s  ", w[i], v) } sub(/ +$/,"",line); print line } }'; }

total=$(wc -l <"$rows" | tr -d ' ')
n_remove=$(awk -F '\t' '$1=="remove"' "$rows" | wc -l | tr -d ' ')
n_keep=$(( total - n_remove ))

echo "repo:      $repo"
if [ "$apply" = yes ]; then echo "mode:      APPLY (removes everything listed, and the worktrees' local branches)"
else echo "mode:      dry run (nothing is changed; pass --apply to remove)"; fi
echo "pr lookup: $pr_lookup_note"
echo "worktrees: $total examined, $n_remove to remove, $n_keep kept"
echo "derived:   $(wc -l <"$derived" | tr -d ' ') WorkoutTracker folders examined, $n_derived to remove ($(size_of "$(sum_kb "$derived" 2)"))"
[ "$legacy_sims" = no ] || echo "sims:      $(wc -l <"$sims" | tr -d ' ') pre-Simlock simulators, $n_sims to remove (simctl reports $(human "$(sum_kb "$sims" 4)"))"
echo

echo "CANDIDATES"
if [ "$n_remove" -eq 0 ]; then
    echo "  none"
else
    { printf 'BRANCH\tPR\tSTATE\tSIZE\tLAST COMMIT\tREMOTE\tWORKTREE\n'
      awk -F '\t' '$1=="remove" { printf "%s\t#%s\t%s\t%s\t%s\t%s\t%s\n", $2,$3,$4,$5,$6,$7,$10 }' "$rows"
    } | align | sed 's/^/  /'
fi
echo

print_orphans
echo "KEPT"
{ printf 'BRANCH\tREASON\tWORKTREE\n'
  awk -F '\t' '$1=="keep" { printf "%s\t%s\t%s\n", $2,$9,$10 }' "$rows"
} | align | sed 's/^/  /'
echo

if [ "$apply" != yes ]; then
    echo "Dry run. Re-run with --apply to remove the $n_remove worktree(s), $n_derived DerivedData folder(s) and $n_sims simulator(s) above."
    exit 0
fi

fail=0
while IFS=$'\t' read -r row_state wt branch scanned_head pr_oid; do
    if [ "$row_state" = lane ]; then
        echo "removing lane $wt"
        lane_rc=0
        "$lane_sh" down --if-idle "$lane_idle_days" "$(basename "$wt")" >"$work/lane.out" 2>"$work/lane.err" || lane_rc=$?
        case $lane_rc in
            0) sed 's/^/  /' "$work/lane.err" ;;
            1) sed 's/^/  /' "$work/lane.err" >&2; fail=1 ;;
            *) echo "  FAILED (lane.sh exit $lane_rc): $(cat "$work/lane.err")" >&2; fail=1 ;;
        esac
        continue
    fi
    echo "removing $wt ($branch)"
    # The verdict above was decided when the scan ran, and the scan takes
    # roughly a minute on a large tree. Another agent can commit in that
    # window, leaving a clean worktree that `git worktree remove` accepts and
    # a branch that `git branch -D` force-deletes along with the new commit.
    # Re-derive the two facts that can move before touching anything.
    live_head=$(git -C "$wt" rev-parse HEAD 2>/dev/null)
    if [ "$live_head" != "$scanned_head" ]; then
        echo "  SKIPPED: HEAD moved to ${live_head:-unreadable} since the scan" >&2
        fail=1
        continue
    fi
    if ! worktree_is_clean "$wt"; then
        echo "  SKIPPED: the working tree is no longer clean" >&2
        fail=1
        continue
    fi
    live_remote=$(compute_remote "$wt" "$pr_oid")
    if ! remote_is_safe "$live_remote"; then
        echo "  SKIPPED: now holds commits the PR never received ($live_remote)" >&2
        fail=1
        continue
    fi
    if git worktree remove "$wt" 2>"$work/rm.err"; then
        echo "  worktree removed"
    else
        echo "  FAILED to remove worktree: $(cat "$work/rm.err")" >&2
        fail=1
        continue
    fi
    if git branch -D -- "$branch" >/dev/null 2>"$work/br.err"; then
        echo "  branch $branch deleted"
    else
        echo "  FAILED to delete branch $branch: $(cat "$work/br.err")" >&2
        fail=1
    fi
done < <(awk -F '\t' '$1=="remove" { printf "%s\t%s\t%s\t%s\t%s\n", $4, $10, $2, $11, $12 }' "$rows")

remove_orphans

echo
echo "git worktree list now:"
git worktree list | sed 's/^/  /'
exit "$fail"
