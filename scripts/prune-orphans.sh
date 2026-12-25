# shellcheck shell=bash
# shellcheck disable=SC2154,SC2034  # prune-merged-worktrees.sh sets and reads the shared names
# What prune-merged-worktrees.sh removes besides worktrees: DerivedData whose checkout is gone, and
# under --legacy-sims the pre-Simlock simulators.
orphans_dir=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
# shellcheck source=scripts/derived-data.sh
. "$orphans_dir/derived-data.sh" || exit 2
# shellcheck source=scripts/legacy-sims.sh
. "$orphans_dir/legacy-sims.sh" || exit 2

# Prints why the checkout at $1 no longer needs its DerivedData, "in use", or "unproven: <why>".
derived_reason() {
    local checkout=$1 parent
    parent=$(dirname "$checkout")
    if checkout=$checkout awk -F '\t' '$1 == "remove" && index(ENVIRON["checkout"] "/", $10 "/") == 1 { f = 1 } END { exit !f }' "$rows"; then
        echo "worktree is a candidate above"
    elif [ -e "$checkout" ]; then
        echo "in use"
    elif [ ! -d "$parent" ]; then
        echo "unproven: $parent is missing too"
    elif ! checkout=$checkout parent=$parent primary=$primary awk -F '\t' '
            { sub(/\/[^\/]*$/, "", $10) } $10 == ENVIRON["parent"] { f = 1 }
            END { exit !(f || index(ENVIRON["checkout"], ENVIRON["primary"] "/") == 1) }' "$rows"; then
        echo "unproven: no worktree of this repository is beside it"
    else
        echo "checkout is gone"
    fi
}

human() { awk -v kb="$1" 'BEGIN { if (kb >= 1048576) printf "%.1fG", kb / 1048576; else printf "%.0fM", kb / 1024 }'; }
sum_kb() { awk -F '\t' -v c="$2" '$1 == "remove" { s += $c } END { print s + 0 }' "$1"; }
size_of() { if [ "$want_size" = yes ]; then human "$1"; else echo -; fi; }

# Fills $derived with verdict, KB, reason, checkout and folder, and $sims with what legacy_sims prints.
scan_orphans() {
    local folder workspace verdict kb checkout reason
    derived="$work/derived.tsv"
    derived_data_workspaces >"$work/workspaces.tsv" || { echo "could not read DerivedData" >&2; exit 3; }
    while IFS=$'\t' read -r folder workspace; do
        verdict=keep; kb=0; checkout=${workspace%/WorkoutTracker.xcodeproj}
        case "$workspace" in
            "") reason="no readable info.plist"; checkout=- ;;
            /*/WorkoutTracker.xcodeproj) reason=$(derived_reason "$checkout") ;;
            *) reason="unproven: not this project's workspace" ;;
        esac
        case "$reason" in
            "worktree is a candidate above"|"checkout is gone") verdict=remove
                [ "$want_size" = no ] || kb=$(du -sk "$folder" 2>/dev/null | awk '{ print $1 }') ;;
        esac
        printf '%s\t%s\t%s\t%s\t%s\n' "$verdict" "${kb:-0}" "$reason" "$checkout" "$folder"
    done <"$work/workspaces.tsv" >"$derived"

    sims="$work/sims.tsv"
    : >"$sims"
    if [ "$legacy_sims" = yes ]; then
        legacy_sims >"$sims" || { echo "could not list simulators" >&2; exit 3; }
    fi
    n_derived=$(grep -c '^remove' "$derived")
    n_sims=$(grep -c '^remove' "$sims")
}

print_orphans() {
    local kb reason checkout folder verdict udid name used
    echo "DERIVEDDATA"
    if [ "$n_derived" -eq 0 ]; then
        echo "  none"
    else
        { printf 'SIZE\tREASON\tCHECKOUT\tFOLDER\n'
          while IFS=$'\t' read -r _ kb reason checkout folder; do
              printf '%s\t%s\t%s\t%s\n' "$(size_of "$kb")" "$reason" "$checkout" "${folder##*/}"
          done < <(grep '^remove' "$derived")
        } | align | sed 's/^/  /'
    fi
    awk -F '\t' '$1 == "keep" { n[$3]++ } END { for (r in n) printf "  kept %d: %s\n", n[r], r }' "$derived" | sort
    echo

    if [ "$legacy_sims" = yes ]; then
        echo "SIMULATORS"
        if [ ! -s "$sims" ]; then
            echo "  none"
        else
            { printf 'VERDICT\tSIZE\tLAST USED\tREASON\tNAME\tUDID\n'
              while IFS=$'\t' read -r verdict udid name kb used reason; do
                  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$verdict" "$(human "$kb")" "$used" "$reason" "$name" "$udid"
              done <"$sims"
            } | align | sed 's/^/  /'
        fi
        echo
    fi
}

# Sets fail=1 when something listed stays.
remove_orphans() {
    local checkout folder udid name
    while IFS=$'\t' read -r _ _ _ checkout folder; do
        # lane.sh down deletes its lane's folder itself.
        [ -e "$folder" ] || continue
        if [ -e "$checkout" ]; then
            echo "SKIPPED DerivedData ${folder##*/}: $checkout is still there" >&2
            fail=1
        elif rm -rf "$folder"; then
            echo "removed DerivedData ${folder##*/} ($checkout)"
        else
            echo "FAILED to remove $folder" >&2
            fail=1
        fi
    done < <(grep '^remove' "$derived")

    while IFS=$'\t' read -r _ udid name _; do
        if delete_legacy_sim "$udid" 2>"$work/sim.err"; then
            echo "removed simulator $name ($udid)"
        else
            echo "simulator $name ($udid) not removed: $(cat "$work/sim.err")" >&2
            fail=1
        fi
    done < <(grep '^remove' "$sims")
}
