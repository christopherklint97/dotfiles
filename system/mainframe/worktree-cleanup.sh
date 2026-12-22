#!/usr/bin/env bash
# Weekly removal of finished git worktrees on the mainframe Pi.
# Installed as ~/.local/bin/worktree-cleanup, run by the systemd user timer worktree-cleanup.timer
# (Sun 04:00).
#
#   worktree-cleanup [--dry-run] [--min-age-days N] [DIR...]
#
# Looks only at the direct children of ~/worktrees and ~/.hermes/worktrees, or at the DIRs given.
# A worktree is removed, with its local branch, only when all of this holds:
#   - its HEAD is in origin's default branch, or is a commit of a PR merged into that branch
#   - no modified, staged or untracked files, and no ignored files beyond the rebuildable ones below
#   - not locked, no process working in it, no running container mounting it
#   - nothing committed or checked out in it for N days (default 3)
# Checkouts under ~/services run production and are never removed, even when given as DIR.
# Anything else is kept and listed with the reason. When a check cannot be made, it is kept.
# Logs: journalctl --user -u worktree-cleanup
#
# Install (from ~/dotfiles/system/mainframe):
#   install -m 755 worktree-cleanup.sh ~/.local/bin/worktree-cleanup
#   install -m 644 worktree-cleanup.service worktree-cleanup.timer ~/.config/systemd/user/
#   systemctl --user daemon-reload
#   systemctl --user enable --now worktree-cleanup.timer
# Pause: systemctl --user disable --now worktree-cleanup.timer
set -uo pipefail

ROOTS=("$HOME/worktrees" "$HOME/.hermes/worktrees")
# Last path component of ignored files that a build, install, dev server or test run recreates
# (.auth: demo log-ins of browser tests, dev.db: the dev server's local database).
REBUILDABLE='^(node_modules|\.output|dist|build|\.vite|\.nitro|\.tanstack|\.turbo|\.cache|coverage|test-results|playwright-report|blob-report|__pycache__|\.pytest_cache|\.ruff_cache|\.mypy_cache|\.venv|.*\.tsbuildinfo|\.auth|dev\.db(-shm|-wal)?)$'

dry=0 min_age=3 dirs=()
while (($#)); do
	case $1 in
	--dry-run) dry=1 ;;
	--min-age-days)
		min_age=${2:-}
		[[ $min_age =~ ^[0-9]+$ ]] || { echo "--min-age-days needs a number" >&2; exit 2; }
		shift ;;
	-*) echo "unknown option: $1" >&2; exit 2 ;;
	*) dirs+=("$1") ;;
	esac
	shift
done
if ((!${#dirs[@]})); then
	for root in "${ROOTS[@]}"; do
		for d in "$root"/*/; do [[ -d $d ]] && dirs+=("${d%/}"); done
	done
fi

removed=0 kept=0 failed=0
keep() { echo "keep    $1: $2"; kept=$((kept + 1)); }

mounts=$(set -e; ids=$(docker ps -q); [[ -z $ids ]] || docker inspect --format '{{range .Mounts}}{{println .Source}}{{end}}' $ids) ||
	{ echo "cannot list container mounts; nothing removed" >&2; exit 1; }

# Prints the reason when something runs in or mounts the directory.
in_use() {
	local link cwd src
	for link in /proc/[0-9]*/cwd; do
		cwd=$(readlink "$link" 2>/dev/null) || continue
		[[ $cwd == "$1" || $cwd == "$1"/* ]] && { echo "process ${link//[!0-9]/} works in it"; return; }
	done
	while read -r src; do
		[[ $src == "$1" || $src == "$1"/* ]] && { echo "a container mounts it"; return; }
	done <<<"$mounts"
}

declare -A default_of # main repo -> default branch, or "-" when origin could not be fetched
fetch_default() {
	[[ -n ${default_of[$1]:-} ]] && return
	local ref
	default_of[$1]=-
	ref=$(git -C "$1" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null) || ref=origin/main
	timeout 120 git -C "$1" fetch --quiet origin "+refs/heads/${ref#origin/}:refs/remotes/$ref" 2>/dev/null &&
		default_of[$1]=${ref#origin/}
}

for dir in "${dirs[@]}"; do
	[[ -L $dir ]] && continue
	dir=$(realpath -- "$dir") || continue
	[[ -f $dir/.git ]] || continue # a full clone or a plain directory, not a worktree
	name=${dir#"$HOME"/}
	[[ $dir == "$HOME"/services/* ]] && { keep "$name" "production checkout"; continue; }
	wt=(git --no-optional-locks -C "$dir")

	gitdir=$("${wt[@]}" rev-parse --absolute-git-dir 2>/dev/null) &&
		common=$("${wt[@]}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) &&
		head=$("${wt[@]}" rev-parse HEAD 2>/dev/null) || { keep "$name" "git cannot read it"; continue; }
	branch=$("${wt[@]}" symbolic-ref --quiet --short HEAD) || branch=

	[[ -e $gitdir/locked ]] && { keep "$name" "locked"; continue; }
	changed=$(stat -c %Y "$gitdir/logs/HEAD" 2>/dev/null) || changed=$(stat -c %Y "$gitdir/HEAD")
	(($(date +%s) - changed < min_age * 86400)) && { keep "$name" "used in the last $min_age days"; continue; }

	status=$("${wt[@]}" -c core.quotePath=false status --porcelain --untracked-files=normal --ignored=traditional) ||
		{ keep "$name" "git status failed"; continue; }
	n=$(grep -c '^[^!]' <<<"$status")
	((n)) && { keep "$name" "$n unsaved file(s)"; continue; }
	extra=
	while IFS= read -r line; do
		[[ $line == '!! '* ]] || continue
		path=${line#!! } path=${path%/}
		[[ ${path##*/} =~ $REBUILDABLE ]] || extra+=" $path"
	done <<<"$status"
	[[ -n $extra ]] && { keep "$name" "local files git ignores:$extra"; continue; }

	why=$(in_use "$dir")
	[[ -n $why ]] && { keep "$name" "$why"; continue; }

	fetch_default "$common"
	default=${default_of[$common]}
	[[ $default == - ]] && { keep "$name" "could not fetch origin"; continue; }
	if git -C "$common" merge-base --is-ancestor "$head" "refs/remotes/origin/$default"; then
		reason="in $default"
	elif [[ -n $branch ]]; then
		# Squash merges leave the branch's own commits outside the default branch; ask GitHub.
		pr=$(cd "$dir" && timeout 60 gh pr list --state merged --base "$default" --head "$branch" --json number,commits \
			--jq "[.[] | select(any(.commits[]; .oid == \"$head\")) | .number][0] // empty" 2>/dev/null) ||
			{ keep "$name" "could not ask GitHub"; continue; }
		[[ -n $pr ]] || { keep "$name" "not merged ($branch)"; continue; }
		reason="PR #$pr merged"
	else
		keep "$name" "not merged (no branch)"
		continue
	fi

	size=$(du -sh "$dir" 2>/dev/null | cut -f1)
	if ((dry)); then
		echo "would remove $name ($reason, $size)"
	elif git -C "$common" worktree remove "$dir"; then
		echo "removed $name ($reason, $size)"
		if [[ -n $branch && $branch != "$default" && $(git -C "$common" rev-parse "refs/heads/$branch") == "$head" ]]; then
			git -C "$common" branch --quiet -D "$branch" || echo "        branch $branch could not be deleted"
		fi
	else
		echo "FAILED  $name"
		failed=$((failed + 1))
		continue
	fi
	removed=$((removed + 1))
done

((dry)) && verb="would be removed" || verb=removed
echo "$removed $verb, $kept kept, $failed failed"
((failed == 0))
