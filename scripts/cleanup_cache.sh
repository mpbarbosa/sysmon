#!/usr/bin/env bash
# cleanup_cache.sh — Interactive disk space cleanup script
# Prompts for confirmation before deleting each cache/folder.

# The `-e` option causes the script to exit immediately if any command exits with a non-zero status.
# The `-u` option treats unset variables as an error and exits immediately.
# The `-o pipefail` option causes a pipeline to return the exit status of the last command in the pipe that returned a non-zero exit code.
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

total_estimated_bytes=0
any_cleanup_performed=false

# ── helpers ───────────────────────────────────────────────────────────────────

normalize_path() {
	local path="$1"
	realpath -ms -- "$path"
}

path_contains() {
	local parent="$1"
	local child="$2"

	[[ "$parent" == "/" ]] && return 0
	[[ "$child" == "$parent" || "$child" == "$parent"/* ]]
}

collapse_cleanup_candidates() {
	local path normalized
	local skip
	local i n
	local -a paths=()
	local -a normalized_paths=()
	local -a collapsed=()
	local -a normalized_collapsed=()

	for path in "$@"; do
		[[ -n "$path" ]] || continue

		if [[ "$path" != /* ]]; then
			echo "  Warning: skipped non-absolute cleanup candidate: $path" >&2
			continue
		fi

		[[ -e "$path" ]] || continue

		if [[ ! -r "$path" || ( -d "$path" && ! -x "$path" ) ]]; then
			echo "  Warning: could not estimate cleanup candidate: $path" >&2
			continue
		fi

		paths+=("$path")
	done

	# One realpath for the whole list: the widget estimates every minute, and a
	# process per candidate was hundreds of them. NUL-separated, so a newline in
	# a name cannot shift the pairing; a short answer falls back to one by one.
	if [[ "${#paths[@]}" -gt 0 ]]; then
		mapfile -d '' -t normalized_paths < <(realpath -msz -- "${paths[@]}" 2>/dev/null)
		if [[ "${#normalized_paths[@]}" -ne "${#paths[@]}" ]]; then
			normalized_paths=()
			for path in "${paths[@]}"; do
				normalized_paths+=("$(normalize_path "$path")")
			done
		fi
	fi

	for n in "${!paths[@]}"; do
		path=${paths[$n]}
		normalized=${normalized_paths[$n]}
		skip=false

		for i in "${!normalized_collapsed[@]}"; do
			if path_contains "${normalized_collapsed[$i]}" "$normalized"; then
				skip=true
				break
			fi

			if path_contains "$normalized" "${normalized_collapsed[$i]}"; then
				unset 'collapsed[i]' 'normalized_collapsed[i]'
			fi
		done

		[[ "$skip" == true ]] && continue

		collapsed+=("$path")
		normalized_collapsed+=("$normalized")
	done

	printf '%s\n' "${collapsed[@]}"
}

estimate_deletion_bytes() {
	local du_output total
	local -a candidates=()

	if [[ "$#" -eq 0 ]]; then
		echo 0
		return 0
	fi

	while IFS= read -r candidate; do
		[[ -n "$candidate" ]] && candidates+=("$candidate")
	done < <(collapse_cleanup_candidates "$@")

	if [[ "${#candidates[@]}" -eq 0 ]]; then
		echo 0
		return 0
	fi

	du_output=$(
		du -sc -B1 -- "${candidates[@]}" \
			2> >(while IFS= read -r line; do
				[[ -n "$line" ]] && echo "  Warning: $line" >&2
			done)
	) || true

	total=$(awk 'END { print ($1 + 0) }' <<<"$du_output")
	echo "${total:-0}"
}

format_bytes() {
	local bytes="${1:-0}"

	awk -v bytes="$bytes" '
BEGIN {
	split("B K M G T P", units, " ")
	value = bytes + 0
	unit_index = 1

	while (value >= 1024 && unit_index < 6) {
		value /= 1024
		unit_index++
	}

	if (unit_index == 1) {
		printf "%d%s", value, units[unit_index]
		exit
	}

	if (value < 10 && value != int(value)) {
		printf "%.1f%s", value, units[unit_index]
		exit
	}

	printf "%.0f%s", value, units[unit_index]
}'
}

print_deletion_estimate() {
	local bytes="$1"
	echo -e "  Deletion estimate : ${BOLD}$(format_bytes "$bytes")${RESET}"
}

# Best-effort total of Docker's on-disk storage, in bytes. Sums the SIZE column
# of `docker system df`; echoes 0 if Docker is unavailable or output is
# unparsable. Docker prints decimal units (1.234GB / 100MB / 512kB), so strip
# the trailing B and let numfmt parse the SI suffix.
docker_storage_bytes() {
	local total=0 size bytes
	while IFS= read -r size; do
		[[ -z "$size" || "$size" == "0B" ]] && continue
		size="${size^^}"       # 512kB -> 512KB so numfmt accepts the suffix
		bytes=$(numfmt --from=si "${size%B}" 2>/dev/null) || bytes=0
		(( total += bytes )) || true
	done < <(docker system df --format '{{.Size}}' 2>/dev/null)
	echo "$total"
}

# Best-effort count of the bytes a full uv cache eviction would really free, in
# bytes; echoes 0 when there is no cache. uv installs into a virtualenv by
# hardlinking out of archive-v0, so a cached file and the installed file are one
# inode: dropping the cache link frees nothing while the virtualenv still holds
# the other link, yet du bills those blocks to the cache all the same. On the
# development machine that gap was 7.2 GiB of a 9.0 GiB cache. An inode counts
# only when every one of its links sits inside the cache, which keeps the number
# to what actually comes back.
#
# Hardlinking is uv's default wherever the filesystem has no reflink support.
# Under --link-mode=copy each side owns its inode and this still holds; under
# reflink/clone the blocks are shared copy-on-write and this overstates, which is
# why it stays an estimate.
uv_reclaimable_archive_bytes() {
	local cache_dir="${UV_CACHE_DIR:-$HOME/.cache/uv}"
	local archive_dir="$cache_dir/archive-v0"
	local entry
	local -a others=()

	if [[ ! -d "$archive_dir" ]]; then
		echo 0
		return 0
	fi

	# Everything in the cache beside archive-v0, so the two finds below cover each
	# file once. This cache held 1.4 million files on the development machine, and
	# walking the whole of it as well as archive-v0 was the slowest single step of
	# the widget's estimate.
	for entry in "$cache_dir"/* "$cache_dir"/.[!.]* "$cache_dir"/..?*; do
		[[ -e "$entry" && "$entry" != "$archive_dir" ]] && others+=("$entry")
	done

	# A link count has to be compared against links found anywhere in the cache.
	# Lines carry no path, which keeps filenames with spaces or newlines out of the
	# arithmetic. A file with one link needs no lookup: its only link is right here.
	{
		find "$archive_dir" -type f -printf 'a %n %b %i\n' 2>/dev/null || true
		if [[ "${#others[@]}" -gt 0 ]]; then
			find "${others[@]}" -type f -links +1 -printf 'o %i\n' 2>/dev/null || true
		fi
	} | awk '
		$1 == "o" { seen[$2]++; next }
		$2 == 1 { total += $3; next }
		{ seen[$4]++; nlink[$4] = $2; blocks[$4] = $3 }
		END {
			for (i in nlink)
				if (seen[i] >= nlink[i]) total += blocks[i]
			printf "%d\n", total * 512
		}
	' 2>/dev/null || echo 0
}

mark_cleanup_performed() {
	any_cleanup_performed=true
}

record_path_cleanup() {
	local bytes="$1"
	mark_cleanup_performed
	(( total_estimated_bytes += bytes ))
}

path_size() {
	format_bytes "$(estimate_deletion_bytes "$1")"
}

append_cleanup_candidates() {
	local candidate
	for candidate in "$@"; do
		cleanup_candidates+=("$candidate")
	done
}

# Claude Code keeps one state folder per project under ~/.claude/projects, named
# after the project's working directory with every '/' and '.' flattened to '-'.
# That mangling is not reversible — both characters collapse to the same '-' — so
# the folder name cannot be read back as a path. The recorded project directory,
# the "cwd" field inside the folder's own *.jsonl transcripts, is the only
# authoritative source. State is orphaned when that directory no longer exists.
#
# Two guards keep this away from data worth having:
#   - no transcript: nothing records a directory, so orphanhood is undecidable.
#     Such folders also hold memory/ notes with no session attached.
#   - memory/ holds files: those notes outlive the directory they were taken in.
#
# Liveness is deliberately not consulted. A running session's working directory
# exists by definition, so the -e check already excludes it.
collect_orphan_claude_projects() {
	local projects_dir="$HOME/.claude/projects"
	local dir file newest cwd

	[[ -d "$projects_dir" ]] || return 0

	for dir in "$projects_dir"/*/; do
		[[ -d "$dir" ]] || continue

		# Shell builtins rather than `ls -t | head` and `grep | head | cut`: there
		# is a folder per project, and the widget runs this every minute.
		newest=""
		for file in "$dir"*.jsonl; do
			[[ -e "$file" ]] || continue
			[[ -z "$newest" || "$file" -nt "$newest" ]] && newest="$file"
		done
		[[ -n "$newest" ]] || continue

		# -m1 stops at the first matching line, which can hold several matches.
		# `|| true`: a transcript that records no directory is not an error.
		cwd=$(grep -o -m1 '"cwd":"[^"]*"' "$newest" 2>/dev/null || true)
		cwd=${cwd%%$'\n'*}
		cwd=${cwd#'"cwd":"'}
		cwd=${cwd%'"'}
		[[ -n "$cwd" ]] || continue
		[[ -e "$cwd" ]] && continue

		[[ -n "$(find "$dir/memory" -type f -print -quit 2>/dev/null)" ]] && continue

		printf '%s\n' "${dir%/}"
	done
}

# Cursor keeps its workspace checkpoints as a bare git object store, one per
# workspace, under ~/.config/Cursor/snapshots/stores/<id>/objects. A repack that
# is interrupted leaves the packfile it was writing behind as objects/pack/.tmp*,
# and nothing ever collects those: on the development machine 84 of them held
# 8.35G against 1.49G of live packs.
#
# They are unreachable by construction. git reads a pack only through a matching
# .idx, and a temp write has none, so no object in a .tmp* file can be found even
# while the file sits there. Deleting one cannot lose a checkpoint.
#
# The age gate is the one guard that matters. A repack running right now owns its
# temp file, and removing it mid-write would corrupt that repack, so only files a
# day or more old are listed -- by then no live repack holds them.
collect_stale_cursor_snapshot_temp_packs() {
	local stores_dir="$HOME/.config/Cursor/snapshots/stores"

	[[ -d "$stores_dir" ]] || return 0

	# -mindepth/-maxdepth 4 pins the match to <id>/objects/pack/.tmp*, so a .tmp*
	# file anywhere else under the store is left alone.
	find "$stores_dir" -mindepth 4 -maxdepth 4 -path '*/objects/pack/.tmp*' \
		-type f -mtime +1 -print 2>/dev/null || true
}

# Every running process's executable, one per line.
#
# The same single stat over all of /proc as running_process_cwds, and for the
# same reasons. A binary replaced by an update while it runs reads back with a
# " (deleted)" suffix, which is dropped so the basename still matches.
running_process_exes() {
	stat -c '%N' /proc/[0-9]*/exe 2>/dev/null \
		| sed -n "s|^'/proc/[0-9]*/exe' -> '\(.*\)'$|\1|p" \
		| sed 's| (deleted)$||' || true
}

# Whether Cursor is running: 0 yes, 1 no, 2 could not tell.
#
# Matched on the executable, never the command line, for the reason given at
# android_emulator_running. Cursor ships as an AppImage, so the process shows up
# both as the AppImage itself and as a binary under its /tmp/.mount_* mount.
# cursor-agent counts too: whether it shares these stores is not documented, and
# waiting for it costs nothing.
#
# This script's own shell always has an executable, so reading none at all means
# the read failed. Callers must treat 2 like 0.
cursor_running_state() {
	local exe
	local seen=0

	while IFS= read -r exe; do
		[[ -n "$exe" ]] || continue
		seen=1
		case "$exe" in
			*/[Cc]ursor|*/[Cc]ursor*.AppImage|*/.mount_[Cc]ursor*/*|*/cursor-agent/versions/*)
				return 0
				;;
		esac
	done < <(running_process_exes)

	[[ "$seen" -eq 1 ]] || return 2
	return 1
}

# True when nothing anywhere in the store was written in the last `days` days.
# A find that fails has not answered the question, so it counts as not idle.
cursor_store_is_idle() {
	local store="$1"
	local days="$2"
	local recent

	recent=$(find "$store" -mtime "-$days" -print -quit 2>/dev/null) || return 1
	[[ -z "$recent" ]]
}

# Whole Cursor checkpoint stores that have gone unused, one path per line.
#
# Section 38 clears the debris inside these stores; this is the history itself,
# so what it costs is real: the checkpoints for that folder are gone. The folder
# the store was taken from is not touched.
#
# Only directories holding an objects/ directory are listed, so anything Cursor
# may put beside the stores later is left alone. Nothing is listed while Cursor
# runs, or when that could not be determined.
collect_idle_cursor_snapshot_stores() {
	local stores_dir="$HOME/.config/Cursor/snapshots/stores"
	local days="${CURSOR_STORE_IDLE_DAYS:-30}"
	local store
	local state=0

	[[ -d "$stores_dir" ]] || return 0
	cursor_running_state || state=$?
	[[ "$state" -eq 1 ]] || return 0

	for store in "$stores_dir"/*/; do
		store=${store%/}
		[[ -d "$store/objects" && ! -L "$store" ]] || continue
		cursor_store_is_idle "$store" "$days" || continue
		printf '%s\n' "$store"
	done
}

# The top-level names a store covers, busiest first, e.g. "projects, plans".
#
# A store is named by an opaque id and records no path, so this is the only clue
# to which folder it belongs to. The names come from its git index, parsed here
# because the store is not a repository git would open. Prints nothing for an
# index it cannot read (version 4 compresses its paths).
cursor_store_top_names() {
	python3 - "$1/secondary-index-baseline" 2>/dev/null <<'PY' || true
import collections, struct, sys
data = open(sys.argv[1], "rb").read()
magic, version, count = struct.unpack(">4sII", data[:12])
if magic != b"DIRC" or version not in (2, 3):
    sys.exit(1)
names = collections.Counter()
pos = 12
for _ in range(count):
    flags = struct.unpack(">H", data[pos + 60:pos + 62])[0]
    start = pos + (64 if flags & 0x4000 else 62)
    end = data.index(b"\0", start)
    names[data[start:end].split(b"/")[0].decode("utf-8", "replace")] += 1
    pos += (end - pos + 8) // 8 * 8
top = [n for n, _ in names.most_common(4)]
text = ", ".join(top) + (", ..." if len(names) > 4 else "")
print("".join(c if c.isprintable() else "?" for c in text))
PY
}

# Version directories under ~/.local/share/cursor-agent/versions that a live
# process is executing from. A cursor-agent started before an update keeps
# running out of its old directory, so the launcher symlink alone does not
# account for every version still in use.
#
# Fails when no executable could be read at all: this shell always has one, so
# that is a failed read, and the caller must not take it for "none in use".
cursor_agent_versions_in_use() {
	local versions_dir="$1"
	local exe rest
	local -a exes=()

	mapfile -t exes < <(running_process_exes)
	[[ "${#exes[@]}" -gt 0 ]] || return 1

	for exe in "${exes[@]}"; do
		case "$exe" in
			"$versions_dir"/*)
				rest=${exe#"$versions_dir"/}
				printf '%s\n' "${rest%%/*}"
				;;
		esac
	done
}

# cursor-agent never removes the version it replaces: 13 of them had piled up
# here, ~557M each, back to June. Unlike the other "keep the newest" sections,
# which pick by name or mtime, the live version is knowable exactly --
# ~/.local/bin/cursor-agent is a symlink into the directory in use -- so that
# symlink decides what to keep, and any version a running process is executing
# from is kept as well.
#
# When the symlink is missing or dangling, nothing is listed. Guessing by name
# would risk deleting the very version in use, and that is the one outcome
# worth refusing: cursor-agent on PATH from somewhere else is ordinary, while a
# deleted live version leaves no binary to run.
#
# An install extracts into a dot-prefixed staging directory and renames it into
# place when it finishes, so one that is interrupted leaves .<version> behind
# for good: 349M of a five-week-old .2026.10.01-14929f9 sat here, while a
# complete version of the same vintage measured 558M. Those are listed too, but
# they need their own guard -- an install running right now owns its staging
# directory -- so a dot-prefixed directory is only listed once it is a day old.
# A plain `*/` glob never matches a leading dot, which is why they went unseen.
collect_stale_cursor_agent_versions() {
	local versions_dir="$HOME/.local/share/cursor-agent/versions"
	local launcher="$HOME/.local/bin/cursor-agent"
	local live="" target dir name in_use
	local -a candidates=()

	[[ -d "$versions_dir" ]] || return 0

	# -e, not -f: a dangling symlink resolves fine under -f, and a live version
	# that is no longer on disk must not be treated as known.
	target=$(readlink -e "$launcher" 2>/dev/null) || return 0
	case "$target" in
		"$versions_dir"/*)
			live=${target#"$versions_dir"/}
			live=${live%%/*}
			;;
		*) return 0 ;;
	esac
	[[ -n "$live" ]] || return 0

	in_use=$(cursor_agent_versions_in_use "$versions_dir") || return 0

	# Both globs: `*/` skips a leading dot, `.[!.]*/` picks up the staging
	# directories and skips `.` and `..`. A glob that matches nothing stays
	# literal, which the -d test below drops.
	candidates=("$versions_dir"/*/ "$versions_dir"/.[!.]*/)

	for dir in "${candidates[@]}"; do
		[[ -d "$dir" ]] || continue
		name=$(basename "$dir")
		[[ "$name" == "$live" ]] && continue
		[[ $'\n'"$in_use"$'\n' == *$'\n'"$name"$'\n'* ]] && continue
		# A staging directory an install is still writing is a day's grace away
		# from being listed; a superseded version needs no such wait.
		if [[ "$name" == .* ]] \
			&& [[ -z "$(find "$dir" -maxdepth 0 -mtime +1 -print 2>/dev/null)" ]]; then
			continue
		fi
		printf '%s\n' "${dir%/}"
	done
}

# True while an Android emulator process is alive.
#
# The executable behind /proc/<pid>/exe is the only reliable signal here. The
# obvious `pgrep -f emulator` is not: a command line that merely mentions the
# word matches, and on this machine several do -- Claude Code's own argv lists
# an "emulator" MCP server -- so a command-line match reported a running
# emulator when none existed. A basename match on the real binary cannot be
# fooled that way.
#
# Processes owned by another user cannot be read; those are not ours and cannot
# be holding our AVD open, so skipping them is correct. Reading none at all is a
# failed read, and counts as running so that nothing is offered.
android_emulator_running() {
	local exe
	local -a exes=()

	mapfile -t exes < <(running_process_exes)
	[[ "${#exes[@]}" -gt 0 ]] || return 0

	for exe in "${exes[@]}"; do
		case "${exe##*/}" in
			qemu-system-*|emulator|emulator64-*) return 0 ;;
		esac
	done

	return 1
}

# Quick Boot snapshots: the saved RAM and disk state an AVD resumes from
# instead of cold booting. Deleting one costs a single slow boot and nothing
# else, which is the only part of ~/.android that is regenerable.
#
# Everything around it is state, so the path is pinned to <name>.avd/snapshots
# and nothing else under ~/.android is ever listed. userdata-qemu.img.qcow2 is
# the device's own data, and debug.keystore and adbkey are worse than data:
# losing the keystore makes every already-installed debug build refuse to
# update, and losing adbkey re-prompts every physical device for USB debugging.
#
# Nothing is listed while an emulator runs: snapshots are exactly what a live
# emulator writes on exit.
collect_avd_quickboot_snapshots() {
	local avd_dir="$HOME/.android/avd"
	local snapshots

	[[ -d "$avd_dir" ]] || return 0
	android_emulator_running && return 0

	for snapshots in "$avd_dir"/*.avd/snapshots; do
		[[ -d "$snapshots" ]] || continue
		# An emulator that has never saved state leaves the directory empty.
		[[ -n "$(find "$snapshots" -mindepth 1 -print -quit 2>/dev/null)" ]] || continue
		printf '%s\n' "$snapshots"
	done
}

# Resolves an nvm alias value to the installed version it selects, printing
# nothing when it selects none. Accepts "26", "26.13.0", "v26.13.0" and
# "lts/<name>". lts aliases chain — lts/* holds "lts/lithium", which holds the
# version — so indirection is followed a few levels before giving up. An alias
# pointing at a version that is not installed resolves to nothing.
resolve_node_alias() {
	local want="$1"
	shift
	local alias_dir="$HOME/.nvm/alias"
	local v best="" hops=0

	# A dangling alias is normal. The -f guard matters as well as the `|| true`:
	# `< missing` is reported by the shell itself, so tr's own 2>/dev/null does
	# not suppress it and the message leaks into the widget's output.
	while [[ "$want" == lts/* ]] && (( hops < 5 )); do
		if [[ -f "$alias_dir/$want" ]]; then
			want=$(tr -d '[:space:]' < "$alias_dir/$want" 2>/dev/null || true)
		else
			want=""
		fi
		hops=$(( hops + 1 ))
	done

	[[ -n "$want" ]] || return 0
	[[ "$want" == v* ]] || want="v$want"

	for v in "$@"; do
		if [[ "$v" == "$want" ]]; then
			printf '%s\n' "$v"
			return 0
		fi
		# A partial alias ("v26") selects the newest installed release in that
		# series, which is what `nvm use 26` would pick.
		if [[ "$v" == "$want".* ]]; then
			if [[ -z "$best" ]] ||
				[[ "$(printf '%s\n%s\n' "${best#v}" "${v#v}" | sort -V | tail -1)" == "${v#v}" ]]; then
				best="$v"
			fi
		fi
	done

	[[ -n "$best" ]] && printf '%s\n' "$best"
	return 0
}

# Prints every vX.Y.Z directory under ~/.nvm/versions/node, normalised to a
# leading "v", one per line.
#
# Anything else in there — a partial download, a leftover `system` folder — is
# skipped rather than parsed. Reading a major number out of such a name with
# `grep -oP` matched nothing, which under set -e aborted the entire cleanup run
# at this section and silently skipped every section after it.
# uv names each cache bucket <family>-v<N> and bumps N when that bucket's layout
# changes; a given uv reads only the current N and never opens an older one
# again. Keeping the highest N per family therefore leaves exactly what this uv
# uses and lists the abandoned predecessors — on the development machine
# simple-v21, simple-v25, simple-v26, sdists-v9 and wheels-v6, about 104 MiB that
# uv 0.13.6 cannot reach. archive-v0, which holds the unpacked package content,
# is the only member of its own family and so is always the one kept.
collect_superseded_uv_cache_buckets() {
	local cache_dir="${UV_CACHE_DIR:-$HOME/.cache/uv}"
	local entry name family version
	local -A newest=()

	[[ -d "$cache_dir" ]] || return 0

	for entry in "$cache_dir"/*-v[0-9]*; do
		[[ -d "$entry" ]] || continue
		name=$(basename "$entry")
		family="${name%-v*}"
		version="${name##*-v}"
		# A suffix that is not a plain integer cannot be ordered, so leave it alone.
		[[ "$version" =~ ^[0-9]+$ ]] || continue
		if [[ -z "${newest[$family]:-}" ]] || (( version > newest[$family] )); then
			newest[$family]="$version"
		fi
	done

	for entry in "$cache_dir"/*-v[0-9]*; do
		[[ -d "$entry" ]] || continue
		name=$(basename "$entry")
		family="${name%-v*}"
		version="${name##*-v}"
		[[ "$version" =~ ^[0-9]+$ ]] || continue
		(( version == newest[$family] )) && continue
		printf '%s\n' "$entry"
	done
}

# snapd keeps the previous revision of every snap after a refresh, marked
# "disabled" in `snap list --all`, so `snap revert` has something to go back to.
# refresh.retain cannot go below 2, so this is not a one-off: every refresh
# leaves a new one behind. On the development machine that was 32 revisions and
# 4.4 GiB of a 9.7 GiB /var/lib/snapd/snaps.
#
# snapd is the only thing that may remove them. Deleting the .snap file by hand
# leaves a mount unit and state.json still pointing at the revision. So this
# lists "<name> <revision> <file>" for `snap remove --revision` to act on, and
# the file only for measuring. A revision whose file is missing is left out:
# that is a state this script did not create and should not try to explain.
#
# The Notes column is matched as one whole comma-separated word ("base,disabled",
# "disabled,classic"), never as a substring, so a note that merely contains the
# letters cannot offer a live revision. Sideloaded revisions are numbered x1, x2.
collect_disabled_snap_revisions() {
	local snaps_dir="${SNAPD_SNAPS_DIR:-/var/lib/snapd/snaps}"
	local name rev file

	command -v snap >/dev/null 2>&1 || return 0

	while read -r name rev; do
		[[ -n "$name" && "$rev" =~ ^x?[0-9]+$ ]] || continue
		file="$snaps_dir/${name}_${rev}.snap"
		[[ -f "$file" ]] || continue
		printf '%s %s %s\n' "$name" "$rev" "$file"
	done < <(
		LC_ALL=C snap list --all 2>/dev/null |
			awk 'NR > 1 && ("," $NF ",") ~ /,disabled,/ { print $1, $3 }'
	) || true
}

# Disk use of the given .snap files, in bytes. They are mode 0600 root, so the
# estimate_deletion_bytes route refuses them as unreadable and reports 0 with a
# warning per file. stat needs only the directory, which is world-readable, and
# reads allocated blocks (%b × %B) the way du would.
snap_files_bytes() {
	[[ "$#" -eq 0 ]] && { echo 0; return 0; }
	stat -c '%b %B' -- "$@" 2>/dev/null |
		awk '{ total += $1 * $2 } END { printf "%d\n", total }' || echo 0
}

# Every disabled revision collect_disabled_snap_revisions would offer, in bytes.
disabled_snap_revisions_bytes() {
	local -a files=()
	local name rev file
	while read -r name rev file; do
		[[ -n "$file" ]] && files+=("$file")
	done < <(collect_disabled_snap_revisions)
	snap_files_bytes "${files[@]}"
}

collect_node_versions() {
	local nvm_node_dir="$HOME/.nvm/versions/node"
	local entry

	[[ -d "$nvm_node_dir" ]] || return 0

	# sort -V so callers list versions in release order: a plain glob puts
	# v26.10.0 before v26.2.0, which reads as a mistake in the deletion list.
	for entry in "$nvm_node_dir"/*/; do
		entry=${entry%/}
		entry=${entry##*/}
		[[ "$entry" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
		[[ "$entry" == v* ]] || entry="v$entry"
		printf '%s\n' "$entry"
	done | sort -V
}

# Prints the installed Node versions that are safe to delete, one per line.
#
# Kept, and so never printed:
#   - the newest release of each even (LTS-eligible) major series, so every
#     series a project might pin stays usable, plus the newest version
#     installed overall as a floor;
#   - whatever `node` currently resolves to, when that binary lives under the
#     nvm directory. This is not always the newest or the default — a shell on
#     v26.12.1 while default is v26.13.0 is normal — and deleting it would
#     break the running environment;
#   - the `default` alias target and every `lts/*` alias target, which is what
#     nvm itself would select.
#
# The rule this replaces kept every even-major version outright. Node only
# promotes even majors to LTS, so on a typical install that kept everything and
# the section never freed anything: 20 versions installed, 0 reported stale.
#
# Section 23 and gather_cleanup_estimate_candidates both call this, so the
# deletion estimate and the deletion can never disagree about what is stale.
collect_stale_node_versions() {
	local nvm_node_dir="$HOME/.nvm/versions/node"
	local alias_dir="$HOME/.nvm/alias"
	local entry v resolved active keep_list default_ver
	local -a installed=()

	mapfile -t installed < <(collect_node_versions)
	[[ "${#installed[@]}" -gt 0 ]] || return 0

	# Newest release of each even major series. sort -V puts the highest last,
	# so the last line awk sees for a given major wins. Only even majors are
	# protected as a series: Node never promotes an odd major to LTS, so an odd
	# series that no alias and no running shell points at is fair game.
	keep_list=$(printf '%s\n' "${installed[@]}" | sed 's/^v//' | sort -V |
		awk -F. '$1 % 2 == 0 { newest[$1] = $0 } END { for (m in newest) print "v" newest[m] }')

	# Floor: the newest version overall always survives, so an install whose
	# only Node is an odd major is never left without one.
	keep_list+=$'\n'"v$(printf '%s\n' "${installed[@]}" | sed 's/^v//' | sort -V | tail -1)"

	# The version in use, taken from nvm's own NVM_BIN when it is exported and
	# from PATH otherwise, and only trusted when it really comes from nvm.
	active="${NVM_BIN:-$(command -v node 2>/dev/null || true)}"
	if [[ -n "$active" && "$active" == "$nvm_node_dir"/* ]]; then
		active=${active#"$nvm_node_dir"/}
		active=${active%%/*}
		keep_list+=$'\n'"$active"
	fi

	# `|| true` on every alias read: a missing alias/default file is normal for
	# an install where `nvm alias default` was never run, and reading it under
	# set -e used to abort the whole cleanup run here.
	default_ver=""
	[[ -f "$alias_dir/default" ]] &&
		default_ver=$(tr -d '[:space:]' < "$alias_dir/default" 2>/dev/null || true)
	resolved=$(resolve_node_alias "$default_ver" "${installed[@]}")
	[[ -n "$resolved" ]] && keep_list+=$'\n'"$resolved"

	if [[ -d "$alias_dir/lts" ]]; then
		for entry in "$alias_dir"/lts/*; do
			[[ -f "$entry" ]] || continue
			resolved=$(resolve_node_alias \
				"$(tr -d '[:space:]' < "$entry" 2>/dev/null || true)" "${installed[@]}")
			[[ -n "$resolved" ]] && keep_list+=$'\n'"$resolved"
		done
	fi

	for v in "${installed[@]}"; do
		grep -qxF -- "$v" <<<"$keep_list" || printf '%s\n' "$v"
	done
}

# Every running process's current directory, one per line.
#
# One call for all of /proc, not one per process. The obvious loop costs a fork
# per process -- 760 of them on this machine, 4.2s -- and a sweep that asked it
# about forty worktrees spent four seconds on each of them before timing out.
#
# `stat -c %N` and not `readlink`: this machine's coreutils are uutils, whose
# readlink stops dead at the first argument it cannot read. /proc is full of
# root-owned processes, so one readlink over the whole glob returned a truncated
# list under zsh and *nothing at all* under bash, where the glob's first element
# is a root pid -- with exit status 1 and an empty stderr, so `|| true` hid it
# completely and this gate silently never fired. stat reports each argument
# independently in a single exec (0.03s), and GNU stat prints the same
# "'link' -> 'target'" form, so the parse is portable.
#
# The sed anchors on the left-hand side, which is always /proc/<pid>/cwd and so
# holds no quote or arrow of its own; the target comes last, so matching greedily
# to the final quote is right even for a directory whose name contains " -> ".
#
# Command lines are deliberately not matched: an argv that merely mentions a
# path reports a session that does not exist, the same trap the emulator check
# above documents, and this is the reading that stands between a live session
# and the loss of its checkout.
running_process_cwds() {
	local -a cwds=()
	local link

	mapfile -t cwds < <(
		stat -c '%N' /proc/[0-9]*/cwd 2>/dev/null \
			| sed -n "s|^'/proc/[0-9]*/cwd' -> '\(.*\)'$|\1|p"
	)

	# A stat without %N would report nothing rather than fail, which this gate
	# must never read as "no process is running". Pay the slow certain path
	# instead: one readlink per process, each failure tolerated on its own.
	if [[ "${#cwds[@]}" -eq 0 ]]; then
		for link in /proc/[0-9]*/cwd; do
			readlink "$link" 2>/dev/null || true
		done
		return 0
	fi

	printf '%s\n' "${cwds[@]}"
}

# True when some process's current directory is inside the given path.
#
# Extra arguments are taken as an already-read cwd list, so a caller testing
# many paths pays for one /proc read. Called with the path alone it reads /proc
# itself, which is what the check immediately before a deletion wants: a list
# gathered before a confirmation prompt is a stale answer by then.
path_has_running_process() {
	local dir cwd
	local seen=0
	local -a cwds=()

	dir=$(normalize_path "$1")
	shift

	if [[ "$#" -gt 0 ]]; then
		cwds=("$@")
	else
		mapfile -t cwds < <(running_process_cwds)
	fi

	for cwd in ${cwds[@]+"${cwds[@]}"}; do
		[[ -n "$cwd" ]] || continue
		seen=1
		path_contains "$dir" "$cwd" && return 0
	done

	# Fails closed. An empty list is not "nothing is running": this script's own
	# shell is a process with a working directory, so reading none at all means
	# the read failed, and the question this gate answers is then unanswered.
	# Keeping a worktree costs disk; deleting a live session's checkout costs work.
	[[ "$seen" -eq 1 ]] || return 0

	return 1
}

# True when nothing in the worktree's own tree has been touched for `days`.
#
# node_modules and virtualenv directories are left out: an `npm ci` run weeks
# after the last edit would otherwise make an abandoned checkout look busy.
#
# What this cannot see: a file edited deep in src/ moves no top-level mtime at
# all. That is deliberate, and it is why the idle window is not the gate that
# protects work -- the two checks in worktree_is_disposable and the liveness
# read are. This one only keeps a worktree that is merely between turns from
# being offered in the first place.
#
# The index git keeps for the worktree was tried as a second mtime and
# REJECTED, because reading a worktree must not change how it reads next time.
# A plain `git status` refreshes that index, so the disposability check below
# would have aged its own candidates out of this gate -- and with the widget
# re-estimating every 60 seconds, a worktree touched once would have stayed
# hidden for the whole window. It also measured nothing the other gates miss:
# an edit is either uncommitted, which the status check refuses, or committed,
# which the origin check decides.
worktree_is_idle() {
	local wt="$1"
	local days="$2"
	local recent

	# `find -quit` on the first match: the question is whether anything is
	# newer than the cutoff, not how many things are.
	recent=$(find "$wt" -mindepth 1 -maxdepth 1 \
		-not -name node_modules -not -name '.venv*' \
		-newermt "-${days} days" -print -quit 2>/dev/null || true)

	[[ -z "$recent" ]]
}

# True when removing the worktree loses nothing at all.
worktree_is_disposable() {
	local wt="$1"
	local unpushed

	# Ignored files are not reported, and that is what makes this usable: a
	# worktree's node_modules and its copied .env are ignored by the project,
	# so they are not evidence of work. Anything else -- one modified line, one
	# untracked file -- may exist only here, and refuses the worktree.
	# --no-optional-locks so reading a worktree does not refresh its index:
	# this check runs from the 60-second estimate, and a measurement that
	# changes what it measures is the bug worktree_is_idle documents.
	[[ -z "$(git --no-optional-locks -C "$wt" status --porcelain 2>/dev/null)" ]] || return 1

	# Commits reachable from HEAD and from no origin/* ref. Merged or not does
	# not matter: a pushed branch nobody merged is still safe, because the
	# commits live on the server. Detached HEAD is covered the same way.
	#
	# Nothing is fetched here. A repository with no origin, or one whose remote
	# refs are stale, counts its commits as unpushed and is left alone -- the
	# error this can make is to keep a worktree, never to delete one.
	unpushed=$(git -C "$wt" rev-list --count HEAD --not --remotes=origin 2>/dev/null) || return 1
	[[ "$unpushed" == 0 ]]
}

# The main checkout a linked worktree belongs to. `git worktree list` always
# prints it first, and `git worktree remove` has to be run from it.
worktree_main_checkout() {
	git -C "$1" worktree list --porcelain 2>/dev/null \
		| awk '/^worktree /{ print substr($0, 10); exit }'
}

# Claude Code worktrees that are finished, in the two layouts this machine
# uses: <repo>.worktrees/<name> beside the repository, which the desktop app
# provisions, and <repo>/.claude/worktrees/<name>, which several projects
# create by hand. Both are full checkouts carrying their own node_modules and
# virtualenvs, which is why a handful of them outweighs every cache this script
# offers: six left behind in one project held 4.4G, all of it rebuildable.
#
# A worktree is listed only when every gate passes, cheapest first:
#   - .git is a file, not a directory, so it is a linked worktree and not a
#     clone that happens to sit in that folder;
#   - nothing in it has been touched for WORKTREE_IDLE_DAYS, because a clean
#     worktree is not evidence of abandonment on its own -- a session between
#     turns leaves exactly the same tree as a session that ended in March;
#   - no live process has its cwd inside it, so a running session's checkout is
#     never swept out from under it;
#   - `git status` is empty and every commit is already on origin.
#
# Deliberately not consulted: whether the branch was merged. A branch pushed and
# never merged has lost nothing when its worktree goes, and a merged branch
# whose worktree still holds an untracked file has.
collect_stale_claude_worktrees() {
	local github_dir="$HOME/Documents/GitHub"
	local idle_days="${WORKTREE_IDLE_DAYS:-14}"
	local wt
	local -a cwds=()

	[[ -d "$github_dir" ]] || return 0

	# Read once and reused for every candidate below.
	mapfile -t cwds < <(running_process_cwds)

	# A glob that matches nothing stays literal, which the -d test drops.
	for wt in "$github_dir"/*.worktrees/*/ "$github_dir"/*/.claude/worktrees/*/; do
		wt=${wt%/}
		[[ -d "$wt" ]] || continue
		[[ -f "$wt/.git" ]] || continue
		worktree_is_idle "$wt" "$idle_days" || continue
		path_has_running_process "$wt" ${cwds[@]+"${cwds[@]}"} && continue
		worktree_is_disposable "$wt" || continue
		printf '%s\n' "$wt"
	done
}

# Every Cargo build directory under ~/Documents/GitHub, one path per line.
#
# The name alone proves nothing: Maven builds into target/ too, and a project is
# free to keep sources in one. The CACHEDIR.TAG inside is not enough either, as
# pytest, ruff, mypy and uv all write that file. Cargo signs its own, so the
# directory must be called target and hold a tag that says cargo made it.
#
# Sections 31 and 47 both start here, so neither can reach outside a Cargo build.
#
# The search stops at each build it finds, and skips the large trees that cannot
# hold one. This runs from the widget's estimate every minute.
collect_cargo_target_dirs() {
	local github_dir="$HOME/Documents/GitHub"

	[[ -d "$github_dir" ]] || return 0

	find "$github_dir" -type d \( \
		\( -name node_modules -o -name .git -o -name .venv \) -prune \
		-o -name target \
		-exec grep -qsxF '# This file is a cache directory tag created by cargo.' '{}/CACHEDIR.TAG' \; \
		-print -prune \) 2>/dev/null || true
}

# The deps/ and incremental/ directories of every Cargo build, one per line.
#
# The depths pin the match to target/<profile>/ and target/<triple>/<profile>/,
# where Cargo puts them, so a build script's own output is not searched.
collect_cargo_temp_dirs() {
	local target

	while IFS= read -r target; do
		find "$target" -mindepth 2 -maxdepth 3 -type d \
			\( -name deps -o -name incremental \) -print -prune 2>/dev/null || true
	done < <(collect_cargo_target_dirs)
}

# True when no file in the build directory was written in the last `days` days.
#
# Files only: section 31 deletes directories in here, which refreshes their
# parents' mtimes and would otherwise hide the rest of the build from section 47
# for the whole window. A find that fails counts as not idle.
cargo_target_is_idle() {
	local target="$1"
	local days="$2"
	local recent

	[[ -d "$target" ]] || return 1
	recent=$(find "$target" -type f -mtime "-$days" -print -quit 2>/dev/null) || return 1
	[[ -z "$recent" ]]
}

# Every running process's working directory and executable, one per line.
#
# Prints nothing unless both could be read: this shell always has each, so an
# empty answer to either means that read failed.
running_process_paths() {
	local cwds exes

	cwds=$(running_process_cwds)
	exes=$(running_process_exes)
	[[ -n "$cwds" && -n "$exes" ]] || return 0
	printf '%s\n%s\n' "$cwds" "$exes"
}

# True when a process runs a binary from the build directory or sits inside it.
#
# Running a program does not touch its mtime, so the idle check cannot see one
# that was built long ago and is open now.
#
# Extra arguments are an already-read running_process_paths list, for a caller
# testing many builds; without them /proc is read now, which is what the check
# right before a deletion needs. Fails closed when nothing could be read.
cargo_target_in_use() {
	local target="$1"
	shift
	local -a paths=("$@")

	[[ "${#paths[@]}" -gt 0 ]] || mapfile -t paths < <(running_process_paths)
	[[ "${#paths[@]}" -gt 0 ]] || return 0
	path_has_running_process "$target" "${paths[@]}"
}

# Whole Cargo build directories that have gone unused, one path per line.
collect_idle_cargo_targets() {
	local days="${CARGO_TARGET_IDLE_DAYS:-30}"
	local target
	local -a paths=()

	# Read once and reused for every build below.
	mapfile -t paths < <(running_process_paths)
	[[ "${#paths[@]}" -gt 0 ]] || return 0

	while IFS= read -r target; do
		cargo_target_is_idle "$target" "$days" || continue
		cargo_target_in_use "$target" "${paths[@]}" && continue
		printf '%s\n' "$target"
	done < <(collect_cargo_target_dirs)
}

# Copilot CLI unpacks every update into <root>/pkg/<platform>/<version>/ and
# never removes the previous one, at about 250 MB a release. Current releases
# use the XDG cache (~/.cache/copilot/pkg/linux-x64); older ones used
# ~/.copilot/pkg/universal. Section 14 once checked only the old path, which
# left 41 versions (8.2 GB) in the cache unseen. Print one platform folder
# per line, from both roots.
copilot_pkg_dirs() {
	local root
	local dir
	for root in "${XDG_CACHE_HOME:-$HOME/.cache}/copilot/pkg" "$HOME/.copilot/pkg"; do
		for dir in "$root"/*/; do
			dir=${dir%/}
			[[ -d "$dir" ]] || continue
			[[ "${dir##*/}" == tmp ]] && continue
			printf '%s\n' "$dir"
		done
	done
}

# Versions in one platform folder, newest first. By version number, not by
# mtime: ls -t would keep whichever folder was touched last.
copilot_versions_newest_first() {
	local entry
	for entry in "$1"/*/; do
		entry=${entry%/}
		[[ -d "$entry" ]] || continue
		printf '%s\n' "${entry##*/}"
	done | sort -V -r
}

# The workspaceStorage entries whose project no longer exists, as NUL-separated
# pairs: the entry, then the project it records (empty when it records none).
#
# Sections 19, 20 and 37 and the estimate all ask here, so what is counted and
# what is deleted cannot disagree. One python for the whole folder, because the
# widget estimates every minute.
#
# workspace.json records a URI, not a path: "file:///home/me/a%20b" under
# "folder", or a .code-workspace file under "workspace". Both have to be decoded
# before looking on disk. Comparing them as text read every project with a space
# or an accent in its path, and every .code-workspace, as gone.
#
# A project that is not on this machine (vscode-remote://, vscode-vfs://, a file
# share) cannot be checked from here, so its entry is never listed. One that
# records no project, or whose workspace.json cannot be read, is: nothing can
# reopen it.
orphaned_workspace_entries() {
	python3 - "$1" 2>/dev/null <<'PY' || true
import glob, json, os, re, sys
from urllib.parse import unquote

def recorded_project(entry):
    try:
        with open(entry + "workspace.json", encoding="utf-8") as f:
            d = json.load(f)
        uri = d.get("folder") or d.get("workspace") or ""
        return uri if isinstance(uri, str) else ""
    except Exception:
        return ""

def project_path(uri):
    """The local path a URI names, or None when it is not on this machine."""
    if uri.startswith("file:///"):
        return unquote(uri[len("file://"):], errors="surrogateescape")
    if re.match(r"[A-Za-z][A-Za-z0-9+.-]*://", uri):
        return None
    return uri

for entry in sorted(glob.glob(glob.escape(sys.argv[1]) + "/*/")):
    path = project_path(recorded_project(entry))
    if path is None or "\0" in path or os.path.exists(path):
        continue
    sys.stdout.buffer.write(os.fsencode(entry) + b"\0" + path.encode("utf-8", "surrogateescape") + b"\0")
PY
}

gather_cleanup_estimate_candidates() {
	local PUPPETEER_DIR="$HOME/.cache/puppeteer/chrome"
	local PUPPETEER_HEADLESS_DIR="$HOME/.cache/puppeteer/chrome-headless-shell"
	local SELENIUM_CD_DIR="$HOME/.cache/selenium/chromedriver/linux64"
	local COPILOT_PKG_DIR
	local COPILOT_SESSIONS_DIR="$HOME/.copilot/session-state"
	local SESSIONS_KEEP=5
	local EXT_DIR="$HOME/.vscode/extensions"
	local ws
	local WS_STORAGE="$HOME/.config/Code/User/workspaceStorage"
	local WS_STORAGE_INSIDERS="$HOME/.config/Code - Insiders/User/workspaceStorage"
	local NVM_NODE_DIR="$HOME/.nvm/versions/node"
	local GITHUB_DIR="$HOME/Documents/GitHub"
	local STALE_DAYS=30
	local AWS_CLI_DIR="/usr/local/aws-cli/v2"
	local GHCUP_GHC_DIR="$HOME/.ghcup/ghc"
	local GHCUP_HLS_DIR="$HOME/.ghcup/hls"
	local MPBARBOSA_BACKUPS_DIR="$HOME/Documents/GitHub/mpbarbosa.com/.backups"
	local d
	local f
	local orphan
	local pkg
	local proj
	local last
	local age
	local temp_pack
	local cursor_store
	local cargo_target
	local avd_snapshots
	local agent_version
	local uv_bucket
	local worktree
	local hls_ver
	local lib_dir
	local ghc_ver
	local v
	local b
	local s
	local -a versions=()
	local -a all_sessions=()
	local -a ext_ids=()
	local -a old_ext_versions=()
	local -a backups=()
	local -a stale=()
	local -a ghc_versions=()

	cleanup_candidates=(
		"$HOME/.cache/JetBrains"
		"$HOME/.cache/Google"
		"$HOME/.local/share/JetBrains"
		"$HOME/.local/share/nvim/mason"
		"$HOME/.local/share/nvim/lazy"
		"$HOME/.cache/pip/http-v2"
		"$HOME/.npm/_cacache"
		"$HOME/.local/share/zed/node/cache"
		"$HOME/.cache/google-chrome/Default/Cache"
		"$HOME/snap/spotify/common/.cache/spotify"
		"$HOME/snap/spotify/common/.cache/mesa_shader_cache_db"
		"$HOME/.config/google-chrome/OptGuideOnDeviceModel"
		"$HOME/.cache/huggingface/hub"
		"$HOME/.config/Code/Cache"
		"$HOME/.config/Code/CachedExtensionVSIXs"
		"$HOME/.config/Code/CachedData"
		"$HOME/.config/Cursor/Cache"
		"$HOME/.config/Cursor/CachedExtensionVSIXs"
		"$HOME/.config/Cursor/CachedData"
		"$HOME/.config/google-chrome/Default/Service Worker/CacheStorage"
		"$HOME/.gradle/caches"
		"$HOME/.android/cache"
	)

	if [[ -d "$PUPPETEER_DIR" ]]; then
		mapfile -t versions < <(ls -1t "$PUPPETEER_DIR")
		if [[ "${#versions[@]}" -gt 1 ]]; then
			for v in "${versions[@]:1}"; do
				append_cleanup_candidates "$PUPPETEER_DIR/$v"
			done
		fi
	fi

	if [[ -d "$PUPPETEER_HEADLESS_DIR" ]]; then
		mapfile -t versions < <(ls -1t "$PUPPETEER_HEADLESS_DIR")
		if [[ "${#versions[@]}" -gt 1 ]]; then
			for v in "${versions[@]:1}"; do
				append_cleanup_candidates "$PUPPETEER_HEADLESS_DIR/$v"
			done
		fi
	fi

	if [[ -d "$SELENIUM_CD_DIR" ]]; then
		mapfile -t versions < <(ls -1 "$SELENIUM_CD_DIR" | sort -V -r)
		if [[ "${#versions[@]}" -gt 1 ]]; then
			for v in "${versions[@]:1}"; do
				append_cleanup_candidates "$SELENIUM_CD_DIR/$v"
			done
		fi
	fi

	while IFS= read -r COPILOT_PKG_DIR; do
		mapfile -t versions < <(copilot_versions_newest_first "$COPILOT_PKG_DIR")
		if [[ "${#versions[@]}" -gt 1 ]]; then
			for v in "${versions[@]:1}"; do
				append_cleanup_candidates "$COPILOT_PKG_DIR/$v"
			done
		fi
	done < <(copilot_pkg_dirs)

	if [[ -d "$COPILOT_SESSIONS_DIR" ]]; then
		mapfile -t all_sessions < <(ls -1t "$COPILOT_SESSIONS_DIR")
		if [[ "${#all_sessions[@]}" -gt "$SESSIONS_KEEP" ]]; then
			for s in "${all_sessions[@]:$SESSIONS_KEEP}"; do
				append_cleanup_candidates "$COPILOT_SESSIONS_DIR/$s"
			done
		fi
	fi

	if [[ -d "$EXT_DIR" ]]; then
		mapfile -t ext_ids < <(
			ls -1 "$EXT_DIR" \
				| grep -v '\.obsolete\|extensions\.json' \
				| sed 's/-[0-9][0-9.]*\(-[a-z0-9_-]*\)*$//' \
				| sort -u
		)

		old_ext_versions=()
		for ext_id in "${ext_ids[@]}"; do
			mapfile -t versions < <(ls -1d "$EXT_DIR/$ext_id"-* 2>/dev/null | sort -t'-' -V -r)
			[[ "${#versions[@]}" -le 1 ]] && continue
			old_ext_versions+=("${versions[@]:1}")
		done
		append_cleanup_candidates "${old_ext_versions[@]}"
	fi

	if [[ -d "$WS_STORAGE" ]]; then
		while IFS= read -r -d '' d && IFS= read -r -d '' ws; do
			append_cleanup_candidates "$d"
		done < <(orphaned_workspace_entries "$WS_STORAGE")

		while IFS= read -r -d '' f; do
			append_cleanup_candidates "$f"
		done < <(find "$WS_STORAGE" -name "state.vscdb.backup" -print0 2>/dev/null)
	fi

	if [[ -d "$WS_STORAGE_INSIDERS" ]]; then
		while IFS= read -r -d '' d && IFS= read -r -d '' ws; do
			append_cleanup_candidates "$d"
		done < <(orphaned_workspace_entries "$WS_STORAGE_INSIDERS")

		while IFS= read -r -d '' f; do
			append_cleanup_candidates "$f"
		done < <(find "$WS_STORAGE_INSIDERS" -name "state.vscdb.backup" -print0 2>/dev/null)
	fi

	mapfile -t stale < <(collect_stale_node_versions)
	for v in ${stale[@]+"${stale[@]}"}; do
		append_cleanup_candidates "$NVM_NODE_DIR/$v"
	done

	if [[ -d "$GITHUB_DIR" ]]; then
		while IFS= read -r nm; do
			proj=$(dirname "$nm")
			last=$(find "$proj" -maxdepth 1 -newer /dev/null -not -path "$nm" \
				-not -name "node_modules" -printf "%T@\n" 2>/dev/null \
				| sort -rn | head -1)
			[[ -z "$last" ]] && continue
			age=$(( (EPOCHSECONDS - ${last%%.*}) / 86400 ))
			if [[ "$age" -ge "$STALE_DAYS" ]]; then
				append_cleanup_candidates "$nm"
			fi
		done < <(find "$GITHUB_DIR" -mindepth 2 -maxdepth 2 -name "node_modules" -type d 2>/dev/null)
	fi

	if [[ -d "$AWS_CLI_DIR" ]]; then
		mapfile -t versions < <(ls -1 "$AWS_CLI_DIR" | grep -v '^current$' | sort -V -r)
		if [[ "${#versions[@]}" -gt 1 ]]; then
			for v in "${versions[@]:1}"; do
				append_cleanup_candidates "$AWS_CLI_DIR/$v"
			done
		fi
	fi

	if [[ -d "$GHCUP_GHC_DIR" ]]; then
		mapfile -t ghc_versions < <(ls -1t "$GHCUP_GHC_DIR")
		if [[ "${#ghc_versions[@]}" -gt 1 ]]; then
			for v in "${ghc_versions[@]:1}"; do
				append_cleanup_candidates "$GHCUP_GHC_DIR/$v"
			done
		fi
	fi

	if [[ -d "$GHCUP_HLS_DIR" ]]; then
		for hls_ver_dir in "$GHCUP_HLS_DIR"/*/; do
			hls_ver=$(basename "$hls_ver_dir")
			lib_dir="$hls_ver_dir/lib/haskell-language-server-${hls_ver}/lib"
			[[ ! -d "$lib_dir" ]] && continue
			for ghc_lib_dir in "$lib_dir"/*/; do
				ghc_ver=$(basename "$ghc_lib_dir")
				if [[ ! -d "$GHCUP_GHC_DIR/$ghc_ver" ]]; then
					append_cleanup_candidates "$ghc_lib_dir"
				fi
			done
		done
	fi

	while IFS= read -r orphan; do
		[[ -n "$orphan" ]] && append_cleanup_candidates "$orphan"
	done < <(collect_orphan_claude_projects)

	while IFS= read -r temp_pack; do
		[[ -n "$temp_pack" ]] && append_cleanup_candidates "$temp_pack"
	done < <(collect_stale_cursor_snapshot_temp_packs)

	# May contain temp packs listed just above; the estimate collapses nested paths.
	while IFS= read -r cursor_store; do
		[[ -n "$cursor_store" ]] && append_cleanup_candidates "$cursor_store"
	done < <(collect_idle_cursor_snapshot_stores)

	while IFS= read -r avd_snapshots; do
		[[ -n "$avd_snapshots" ]] && append_cleanup_candidates "$avd_snapshots"
	done < <(collect_avd_quickboot_snapshots)

	while IFS= read -r agent_version; do
		[[ -n "$agent_version" ]] && append_cleanup_candidates "$agent_version"
	done < <(collect_stale_cursor_agent_versions)

	while IFS= read -r uv_bucket; do
		[[ -n "$uv_bucket" ]] && append_cleanup_candidates "$uv_bucket"
	done < <(collect_superseded_uv_cache_buckets)

	while IFS= read -r worktree; do
		[[ -n "$worktree" ]] && append_cleanup_candidates "$worktree"
	done < <(collect_stale_claude_worktrees)

	# May sit inside a worktree listed just above; the estimate collapses those.
	while IFS= read -r cargo_target; do
		[[ -n "$cargo_target" ]] && append_cleanup_candidates "$cargo_target"
	done < <(collect_idle_cargo_targets)

	if [[ -d "$MPBARBOSA_BACKUPS_DIR" ]]; then
		mapfile -t backups < <(ls -1t "$MPBARBOSA_BACKUPS_DIR")
		if [[ "${#backups[@]}" -gt 1 ]]; then
			for b in "${backups[@]:1}"; do
				append_cleanup_candidates "$MPBARBOSA_BACKUPS_DIR/$b"
			done
		fi
	fi
}

emit_total_deletion_estimate_json() {
	local estimated_bytes docker_bytes uv_bytes snap_bytes uv_fd

	# Started first and read at the end: this walk is most of the estimate's time,
	# and nothing below depends on it.
	exec {uv_fd}< <(uv_reclaimable_archive_bytes)

	gather_cleanup_estimate_candidates
	estimated_bytes=$(estimate_deletion_bytes "${cleanup_candidates[@]}")

	# Docker's storage is reported by `docker system df`, not by a path on disk, so
	# it cannot join cleanup_candidates and has to be added to the du total here.
	# The interactive walkthrough offers this same data for deletion, so omitting it
	# understates the total by the largest single item on most machines.
	docker_bytes=$(docker_storage_bytes)
	(( estimated_bytes += docker_bytes )) || true

	# Same shape as Docker: what a uv cache eviction frees cannot be read off a
	# path, because du charges the cache for blocks the installed virtualenvs keep
	# alive. Section 43 offers this for deletion, so it belongs in the total.
	IFS= read -r uv_bytes <&"$uv_fd" || uv_bytes=0
	exec {uv_fd}<&-
	(( estimated_bytes += uv_bytes )) || true

	# Disabled snap revisions are root-only files, which the du route refuses as
	# unreadable, so they are measured with stat and added here. Section 45.
	snap_bytes=$(disabled_snap_revisions_bytes)
	(( estimated_bytes += snap_bytes )) || true

	printf '{"bytes":%s,"formatted":"%s"}\n' "$estimated_bytes" "$(format_bytes "$estimated_bytes")"
}

# The walkthrough below is 47 sections of top-level code in file order, each
# opened by a `# ── <n>. <title> ──` comment. --only runs one of them and
# nothing else, by reading those markers out of this file and sourcing just the
# lines between the match and the next marker.
#
# So the markers are structure, not decoration: renaming one changes what --only
# selects, and dropping the `<n>.` prefix hides that section from both --only
# and --list-sections while leaving the full walkthrough unchanged -- a break
# nothing else in the script would notice.
#
# Sections are not functions and were never written to be reorderable, so one
# that leans on a variable an earlier section set works in the full run and
# dies under --only on `unbound variable`. TWO DID when this was added: 28 read
# 27's GHCUP_GHC_DIR and 31 read 24's GITHUB_DIR, and both now default their
# own. Reading the sections did not find that -- running all 47 in isolation
# did, which is the check to repeat after adding one.
SELF="${BASH_SOURCE[0]}"
SECTION_MARKER='^# ── [0-9]+\. '

# The numbered sections, as "<n>  <title>".
#
# Parsed with bash parameter expansion rather than sed: the marker's trailing
# rule is drawn with U+2500, and matching that in a bracket expression depends
# on the locale, while `${title%% ─*}` is a literal byte-wise suffix match that
# behaves the same under LC_ALL=C.
list_cleanup_sections() {
	local line num title

	while IFS= read -r line; do
		num=${line#'# ── '}
		num=${num%%.*}
		title=${line#*". "}
		title=${title%% ─*}
		printf '  %2s  %s\n' "$num" "$title"
	done < <(grep -E "$SECTION_MARKER" "$SELF")
}

# Start and end line of each section matching the pattern, one "start end" pair
# per line. A pattern that is all digits matches a section number exactly;
# anything else is a case-insensitive substring of the marker, so `--only
# worktree` and `--only 44` select the same section.
select_cleanup_sections() {
	awk -v pat="$1" '
		/^# ── [0-9]+\. / {
			if (start) { print start, NR - 1; start = 0 }
			num = $0; sub(/^# ── /, "", num); sub(/\..*$/, "", num)
			if (pat ~ /^[0-9]+$/ ? num == pat : index(tolower($0), tolower(pat)))
				start = NR
			next
		}
		# The summary closes the last section; without this a match on the last
		# one would swallow it and print the totals twice.
		/^# ── summary/ { if (start) { print start, NR - 1; start = 0 } }
		END { if (start) print start, NR }
	' "$SELF"
}

run_selected_sections() {
	local pattern="$1"
	local range start end
	local -a ranges=()

	mapfile -t ranges < <(select_cleanup_sections "$pattern")

	if [[ "${#ranges[@]}" -eq 0 ]]; then
		echo -e "${YELLOW}No section matches '$pattern'.${RESET} Sections are:" >&2
		list_cleanup_sections >&2
		return 1
	fi

	for range in "${ranges[@]}"; do
		start=${range%% *}
		end=${range##* }
		# Sourced, not run as a separate process: the prompts, the running
		# totals and the helpers have to be the ones this shell already holds.
		# shellcheck source=/dev/null  # the text comes from this very file
		source <(sed -n "${start},${end}p" "$SELF")
	done
}

print_cleanup_summary() {
	if (( total_estimated_bytes > 0 )); then
		echo -e "\n${GREEN}${BOLD}Cleanup complete. Total deletion estimate: $(format_bytes "$total_estimated_bytes")${RESET}\n"
	elif [[ "$any_cleanup_performed" == true ]]; then
		echo -e "\n${GREEN}${BOLD}Cleanup complete.${RESET}\n"
	else
		echo -e "\n${GREEN}${BOLD}Cleanup complete. Nothing was deleted.${RESET}\n"
	fi
}

only_pattern=""

case "${1:-}" in
--estimate-total-json)
	emit_total_deletion_estimate_json
	exit 0
	;;
--list-sections)
	list_cleanup_sections
	exit 0
	;;
--only)
	only_pattern="${2:-}"
	if [[ -z "$only_pattern" ]]; then
		echo "usage: ${SELF##*/} --only <section number or title text>" >&2
		echo "       ${SELF##*/} --list-sections" >&2
		exit 2
	fi
	;;
esac

confirm() {
	local prompt="$1"
	local answer
	read -rp "$(echo -e "${YELLOW}${prompt} [y/N]: ${RESET}")" answer
	[[ "${answer,,}" == "y" ]]
}

print_header() {
	echo -e "\n${CYAN}${BOLD}──────────────────────────────────────────${RESET}"
	echo -e "${CYAN}${BOLD}  $1${RESET}"
	echo -e "${CYAN}${BOLD}──────────────────────────────────────────${RESET}"
}

delete_folder() {
	local label="$1"
	local path="$2"
	local note="${3:-}"

	print_header "$label"

	if [[ ! -e "$path" ]]; then
		echo -e "${YELLOW}  Not found, skipping: $path${RESET}"
		return
	fi

	local estimated_bytes estimated_size
	estimated_bytes=$(estimate_deletion_bytes "$path")
	estimated_size=$(format_bytes "$estimated_bytes")
	echo -e "  Path : ${BOLD}$path${RESET}"
	print_deletion_estimate "$estimated_bytes"
	[[ -n "$note" ]] && echo -e "  Note : $note"

	if confirm "  Delete?"; then
		rm -rf "$path"
		record_path_cleanup "$estimated_bytes"
		echo -e "  ${GREEN}✓ Deleted (deletion estimate: $estimated_size)${RESET}"
	else
		echo -e "  Skipped."
	fi
}

# VS Code, VS Code Insiders and Cursor are the same editor, so one
# workspaceStorage layout serves all three: an entry per workspace, each
# recording its project path, plus state.vscdb.backup files SQLite leaves
# behind. Sections 19, 20 and 37 are this function with a different path.
#
# orphaned_workspace_entries decides which entries are orphaned.
clean_workspace_storage() {
	local label="$1"
	local ws_storage="$2"
	local d f ws
	local estimated_bytes estimated_size
	local i
	local -a orphans=()
	local -a orphan_projects=()
	local -a backups=()

	print_header "$label"

	if [[ ! -d "$ws_storage" ]]; then
		echo -e "${YELLOW}  Not found, skipping: $ws_storage${RESET}"
		return
	fi

	while IFS= read -r -d '' d && IFS= read -r -d '' ws; do
		orphans+=("$d")
		orphan_projects+=("$ws")
	done < <(orphaned_workspace_entries "$ws_storage")

	if [[ "${#orphans[@]}" -eq 0 ]]; then
		echo -e "  No orphaned workspace entries found."
	else
		echo -e "  Orphaned entries (${#orphans[@]}) — project folder no longer exists:"
		for i in "${!orphans[@]}"; do
			d=${orphans[$i]}
			# printf: a path is data, and echo -e would expand its backslashes.
			printf '    - %s  (%s)  %s\n' "$(basename "$d")" "$(path_size "$d")" \
				"${orphan_projects[$i]:-<no project recorded>}"
		done
		estimated_bytes=$(estimate_deletion_bytes "${orphans[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"

		if confirm "  Delete orphaned entries?"; then
			for d in "${orphans[@]}"; do
				rm -rf "$d"
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Deleted ${#orphans[@]} orphaned workspace storage entries (deletion estimate: $estimated_size)${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi

	while IFS= read -r -d '' f; do
		backups+=("$f")
	done < <(find "$ws_storage" -name "state.vscdb.backup" -print0 2>/dev/null)

	if [[ "${#backups[@]}" -gt 0 ]]; then
		echo -e "  Found ${#backups[@]} state.vscdb.backup file(s):"
		for f in "${backups[@]}"; do
			echo -e "    - $f  ($(path_size "$f"))"
		done
		estimated_bytes=$(estimate_deletion_bytes "${backups[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"
		if confirm "  Delete .vscdb.backup files?"; then
			for f in "${backups[@]}"; do
				rm -f "$f"
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Deleted ${#backups[@]} .vscdb.backup file(s) (deletion estimate: $estimated_size)${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi
}

# --only runs here and nowhere earlier: every helper a section calls -- confirm,
# print_header, delete_folder, clean_workspace_storage -- is defined above this
# line, and a section sourced before them would die on its first prompt.
if [[ -n "$only_pattern" ]]; then
	run_selected_sections "$only_pattern" || exit 1
	print_cleanup_summary
	exit 0
fi

# ── 1. JetBrains cache ────────────────────────────────────────────────────────

delete_folder \
	"JetBrains IDE cache" \
	"$HOME/.cache/JetBrains" \
	"Caches for Fleet, IntelliJ, PyCharm, WebStorm, Toolbox. Rebuilt on next launch."

# ── 2. Android Studio cache ──────────────────────────────────────────────────

delete_folder \
	"Android Studio cache" \
	"$HOME/.cache/Google" \
	"Indexes, compiled classes, and analysis caches for Android Studio. Rebuilt on next launch."

# ── 3. JetBrains local share ─────────────────────────────────────────────────

delete_folder \
	"JetBrains local share" \
	"$HOME/.local/share/JetBrains" \
	"Plugin data, full-line ML models, REST client collections, Toolbox data. Rebuilt on next IDE launch."

# ── 4. Neovim mason + lazy ───────────────────────────────────────────────────

delete_folder \
	"Neovim mason packages" \
	"$HOME/.local/share/nvim/mason" \
	"LSP servers, linters, formatters, debuggers. Reinstalled via :MasonUpdate on next nvim launch."

delete_folder \
	"Neovim lazy plugins" \
	"$HOME/.local/share/nvim/lazy" \
	"Plugin source code managed by lazy.nvim. Reinstalled via :Lazy restore on next nvim launch."

# ── 5. pip HTTP cache ─────────────────────────────────────────────────────────

delete_folder \
	"pip HTTP cache (http-v2)" \
	"$HOME/.cache/pip/http-v2" \
	"pip network response cache. Rebuilt on next install/download."

# ── 6. npm package cache ──────────────────────────────────────────────────────

delete_folder \
	"npm package cache" \
	"$HOME/.npm/_cacache" \
	"Downloaded package tarballs and metadata. Rebuilt on next npm install."

# ── 7. Chrome HTTP cache ──────────────────────────────────────────────────────

delete_folder \
	"Chrome HTTP cache" \
	"$HOME/.cache/google-chrome/Default/Cache" \
	"Cached web resources (images, scripts, fonts). Rebuilt on next browsing session. Close Chrome first."

# ── 8. Spotify cache ─────────────────────────────────────────────────────────

delete_folder \
	"Spotify cache" \
	"$HOME/snap/spotify/common/.cache/spotify" \
	"Electron/Chromium HTTP cache, buffered audio and track data. Rebuilt on next launch. Close Spotify first."

delete_folder \
	"Spotify Mesa shader cache" \
	"$HOME/snap/spotify/common/.cache/mesa_shader_cache_db" \
	"GPU shader cache. Rebuilt on next launch."

# ── 9. Chrome OptGuide on-device model ───────────────────────────────────────

delete_folder \
	"Chrome OptGuide on-device model" \
	"$HOME/.config/google-chrome/OptGuideOnDeviceModel" \
	"Local ML model for Chrome features (tab grouping, history search). Re-downloaded by Chrome automatically."

# ── 10. HuggingFace Hub model cache ───────────────────────────────────────────

delete_folder \
	"HuggingFace Hub model cache" \
	"$HOME/.cache/huggingface/hub" \
	"Downloaded model weights (flan-t5, DialoGPT, sentence-transformers). Re-downloaded on next use."

# ── 11. Puppeteer Chrome — keep only most recent version ──────────────────────

print_header "Puppeteer Chrome — old versions"

PUPPETEER_DIR="$HOME/.cache/puppeteer/chrome"

if [[ ! -d "$PUPPETEER_DIR" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $PUPPETEER_DIR${RESET}"
else
	mapfile -t versions < <(ls -1t "$PUPPETEER_DIR")
	count="${#versions[@]}"

	if [[ "$count" -le 1 ]]; then
		echo -e "  Only one version present, nothing to delete."
	else
		newest="${versions[0]}"
		old_versions=("${versions[@]:1}")
		old_version_paths=()
		echo -e "  Keeping : ${BOLD}$newest${RESET}"
		echo -e "  To delete (${#old_versions[@]} older versions):"
		for v in "${old_versions[@]}"; do
			path="$PUPPETEER_DIR/$v"
			old_version_paths+=("$path")
			echo -e "    - $v  ($(path_size "$path"))"
		done
		estimated_bytes=$(estimate_deletion_bytes "${old_version_paths[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"

		if confirm "  Delete older versions?"; then
			for v in "${old_versions[@]}"; do
				rm -rf "${PUPPETEER_DIR:?}/$v"
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Deleted ${#old_versions[@]} older version(s) (deletion estimate: $estimated_size)${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 12. Puppeteer chrome-headless-shell — keep only most recent version ───────

print_header "Puppeteer chrome-headless-shell — old versions"

PUPPETEER_HEADLESS_DIR="$HOME/.cache/puppeteer/chrome-headless-shell"

if [[ ! -d "$PUPPETEER_HEADLESS_DIR" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $PUPPETEER_HEADLESS_DIR${RESET}"
else
	mapfile -t versions < <(ls -1t "$PUPPETEER_HEADLESS_DIR")
	count="${#versions[@]}"

	if [[ "$count" -le 1 ]]; then
		echo -e "  Only one version present, nothing to delete."
	else
		newest="${versions[0]}"
		old_versions=("${versions[@]:1}")
		old_version_paths=()
		echo -e "  Keeping : ${BOLD}$newest${RESET}"
		echo -e "  To delete (${#old_versions[@]} older versions):"
		for v in "${old_versions[@]}"; do
			path="$PUPPETEER_HEADLESS_DIR/$v"
			old_version_paths+=("$path")
			echo -e "    - $v  ($(path_size "$path"))"
		done
		estimated_bytes=$(estimate_deletion_bytes "${old_version_paths[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"

		if confirm "  Delete older versions?"; then
			for v in "${old_versions[@]}"; do
				rm -rf "${PUPPETEER_HEADLESS_DIR:?}/$v"
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Deleted ${#old_versions[@]} older version(s) (deletion estimate: $estimated_size)${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 13. Selenium chromedriver — keep only most recent version ────────────────

print_header "Selenium chromedriver — old versions"

SELENIUM_CD_DIR="$HOME/.cache/selenium/chromedriver/linux64"

if [[ ! -d "$SELENIUM_CD_DIR" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $SELENIUM_CD_DIR${RESET}"
else
	mapfile -t versions < <(ls -1 "$SELENIUM_CD_DIR" | sort -V -r)
	count="${#versions[@]}"

	if [[ "$count" -le 1 ]]; then
		echo -e "  Only one version present, nothing to delete."
	else
		newest="${versions[0]}"
		old_versions=("${versions[@]:1}")
		old_version_paths=()
		echo -e "  Keeping : ${BOLD}$newest${RESET}"
		echo -e "  To delete (${#old_versions[@]} older versions):"
		for v in "${old_versions[@]}"; do
			path="$SELENIUM_CD_DIR/$v"
			old_version_paths+=("$path")
			echo -e "    - $v  ($(path_size "$path"))"
		done
		estimated_bytes=$(estimate_deletion_bytes "${old_version_paths[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"

		if confirm "  Delete older versions?"; then
			for v in "${old_versions[@]}"; do
				rm -rf "${SELENIUM_CD_DIR:?}/$v"
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Deleted ${#old_versions[@]} older version(s) (deletion estimate: $estimated_size)${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 14. GitHub Copilot CLI — old versions ────────────────────────────────────

print_header "GitHub Copilot CLI — old versions"

mapfile -t copilot_pkg_dir_list < <(copilot_pkg_dirs)
old_version_paths=()

if [[ "${#copilot_pkg_dir_list[@]}" -eq 0 ]]; then
	echo -e "${YELLOW}  Not found, skipping: ${XDG_CACHE_HOME:-$HOME/.cache}/copilot/pkg, $HOME/.copilot/pkg${RESET}"
else
	# Keep the newest version in each platform folder; offer the rest.
	for COPILOT_PKG_DIR in "${copilot_pkg_dir_list[@]}"; do
		mapfile -t versions < <(copilot_versions_newest_first "$COPILOT_PKG_DIR")
		[[ "${#versions[@]}" -eq 0 ]] && continue
		echo -e "  ${COPILOT_PKG_DIR/#$HOME/\~}"
		echo -e "    Keeping : ${BOLD}${versions[0]}${RESET}"
		for v in "${versions[@]:1}"; do
			path="$COPILOT_PKG_DIR/$v"
			old_version_paths+=("$path")
			echo -e "    - $v  ($(path_size "$path"))"
		done
	done

	if [[ "${#old_version_paths[@]}" -eq 0 ]]; then
		echo -e "  Only the newest version is present, nothing to delete."
	else
		echo -e "  To delete: ${#old_version_paths[@]} older version(s)"
		estimated_bytes=$(estimate_deletion_bytes "${old_version_paths[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"

		if confirm "  Delete older versions?"; then
			deleted=0
			failed=0
			for path in "${old_version_paths[@]}"; do
				if rm -rf "${path:?}"; then
					deleted=$(( deleted + 1 ))
				else
					failed=$(( failed + 1 ))
				fi
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Deleted $deleted older version(s) (deletion estimate: $estimated_size)${RESET}"
			if [[ "$failed" -gt 0 ]]; then
				echo -e "  ${YELLOW}Could not delete $failed version(s)${RESET}"
			fi
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 15. GitHub Copilot CLI — old session state ───────────────────────────────

print_header "GitHub Copilot CLI — old session state"

COPILOT_SESSIONS_DIR="$HOME/.copilot/session-state"
SESSIONS_KEEP=5

if [[ ! -d "$COPILOT_SESSIONS_DIR" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $COPILOT_SESSIONS_DIR${RESET}"
else
	mapfile -t all_sessions < <(ls -1t "$COPILOT_SESSIONS_DIR")
	count="${#all_sessions[@]}"

	if [[ "$count" -le "$SESSIONS_KEEP" ]]; then
		echo -e "  Only $count session(s) present (keeping $SESSIONS_KEEP), nothing to delete."
	else
		old_count=$(( count - SESSIONS_KEEP ))
		old_sessions=("${all_sessions[@]:$SESSIONS_KEEP}")
		old_session_paths=()
		echo -e "  Keeping : ${BOLD}$SESSIONS_KEEP most recent sessions${RESET}"
		echo -e "  To delete: $old_count older session(s)"
		for s in "${old_sessions[@]}"; do
			path="$COPILOT_SESSIONS_DIR/$s"
			old_session_paths+=("$path")
			echo -e "    - $s  ($(path_size "$path"))"
		done
		estimated_bytes=$(estimate_deletion_bytes "${old_session_paths[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"

		if confirm "  Delete older sessions?"; then
			for s in "${old_sessions[@]}"; do
				rm -rf "${COPILOT_SESSIONS_DIR:?}/$s"
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Deleted $old_count older session(s) (deletion estimate: $estimated_size)${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 16. VS Code extensions — old versions ────────────────────────────────────

print_header "VS Code extensions — old versions"

EXT_DIR="$HOME/.vscode/extensions"

if [[ ! -d "$EXT_DIR" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $EXT_DIR${RESET}"
else
	deleted=0

	mapfile -t ext_ids < <(
		ls -1 "$EXT_DIR" \
			| grep -v '\.obsolete\|extensions\.json' \
			| sed 's/-[0-9][0-9.]*\(-[a-z0-9_-]*\)*$//' \
			| sort -u
	)

	old_ext_versions=()
	for ext_id in "${ext_ids[@]}"; do
		mapfile -t versions < <(ls -1d "$EXT_DIR/$ext_id"-* 2>/dev/null | sort -t'-' -V -r)
		[[ "${#versions[@]}" -le 1 ]] && continue
		old_ext_versions+=("${versions[@]:1}")
	done

	if [[ "${#old_ext_versions[@]}" -eq 0 ]]; then
		echo -e "  No duplicate extension versions found."
	else
		echo -e "  To delete (${#old_ext_versions[@]} old version(s)):"
		for v in "${old_ext_versions[@]}"; do
			echo -e "    - $(basename "$v")  ($(path_size "$v"))"
		done
		estimated_bytes=$(estimate_deletion_bytes "${old_ext_versions[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"

		if confirm "  Delete old extension versions?"; then
			for v in "${old_ext_versions[@]}"; do
				rm -rf "$v"
				(( ++deleted ))
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Removed $deleted old extension version(s) (deletion estimate: $estimated_size)${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 17. VS Code HTTP cache ────────────────────────────────────────────────────

delete_folder \
	"VS Code HTTP cache" \
	"$HOME/.config/Code/Cache" \
	"Electron/Chromium HTTP cache for the editor UI and webviews. Rebuilt on next launch. Close VS Code first."

# ── 18. VS Code cached extension VSIXs ───────────────────────────────────────

delete_folder \
	"VS Code cached extension VSIXs" \
	"$HOME/.config/Code/CachedExtensionVSIXs" \
	"Downloaded VSIX packages. Pure download cache — re-fetched by VS Code on demand."

# ── 19. VS Code WorkspaceStorage — orphaned entries + vscdb backups ─────────

clean_workspace_storage \
	"VS Code WorkspaceStorage — orphaned entries" \
	"$HOME/.config/Code/User/workspaceStorage"

# ── 20. VS Code Insiders WorkspaceStorage — orphaned entries + vscdb backups ─

clean_workspace_storage \
	"VS Code Insiders WorkspaceStorage — orphaned entries" \
	"$HOME/.config/Code - Insiders/User/workspaceStorage"

# ── 21. Chrome Service Worker CacheStorage ───────────────────────────────────

delete_folder \
	"Chrome Service Worker CacheStorage" \
	"$HOME/.config/google-chrome/Default/Service Worker/CacheStorage" \
	"Offline assets cached by websites/PWAs. Rebuilt automatically. Close Chrome before deleting."

# ── 22. Heavy ML pip packages ─────────────────────────────────────────────────

print_header "Heavy ML pip packages (user-level)"

ML_PACKAGES=(
	torch triton
	nvidia-cublas-cu12 nvidia-cuda-cupti-cu12 nvidia-cuda-nvrtc-cu12 nvidia-cuda-runtime-cu12
	nvidia-cudnn-cu12 nvidia-cufft-cu12 nvidia-cufile-cu12 nvidia-curand-cu12
	nvidia-cusolver-cu12 nvidia-cusparse-cu12 nvidia-cusparselt-cu12 nvidia-nccl-cu12
	nvidia-nvjitlink-cu12 nvidia-nvshmem-cu12 nvidia-nvtx-cu12
	transformers tokenizers safetensors
	sentence-transformers faiss-cpu
	langchain langchain-core langgraph langgraph-checkpoint langgraph-prebuilt langgraph-sdk langsmith
	huggingface_hub hf-xet
)

installed=()
for pkg in "${ML_PACKAGES[@]}"; do
	if pip show "$pkg" &>/dev/null 2>&1; then
		installed+=("$pkg")
	fi
done

if [[ "${#installed[@]}" -eq 0 ]]; then
	echo -e "  No heavy ML packages found, skipping."
else
	echo -e "  Installed packages to remove (${#installed[@]}):"
	for pkg in "${installed[@]}"; do
		echo -e "    - $pkg"
	done

	if confirm "  Uninstall all listed packages?"; then
		pip uninstall -y --break-system-packages "${installed[@]}" 2>&1 | grep -E "Successfully|not installed" || true
		mark_cleanup_performed
		echo -e "  ${GREEN}✓ Done${RESET}"
	else
		echo -e "  Skipped."
	fi
fi

# ── 23. NVM — old Node.js versions ──────────────────────────────────────────

print_header "NVM — old Node.js versions"

NVM_NODE_DIR="$HOME/.nvm/versions/node"

if [[ ! -d "$NVM_NODE_DIR" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $NVM_NODE_DIR${RESET}"
else
	mapfile -t all_versions < <(collect_node_versions)
	mapfile -t stale < <(collect_stale_node_versions)

	# -x and -F matter here. With nothing stale the pattern list is empty, and a
	# bare `grep -v ""` matched every line as a substring and so reported that
	# nothing was kept, on an install where in fact everything was.
	mapfile -t kept < <(
		printf '%s\n' ${all_versions[@]+"${all_versions[@]}"} |
			grep -vxF -f <(printf '%s\n' ${stale[@]+"${stale[@]}"}) || true
	)

	default_ver=""
	[[ -f "$HOME/.nvm/alias/default" ]] &&
		default_ver=$(tr -d '[:space:]' < "$HOME/.nvm/alias/default" 2>/dev/null || true)
	[[ -n "$default_ver" ]] && echo -e "  Default : ${BOLD}$default_ver${RESET}"
	echo -e "  Keeping (${#kept[@]}) : ${BOLD}${kept[*]-}${RESET}"
	echo -e "  Note    : keeps the newest release of each even (LTS) major series,"
	echo -e "            the version in use, and every default/lts alias target."

	if [[ "${#stale[@]}" -eq 0 ]]; then
		echo -e "  No stale Node versions to delete."
	else
		echo -e "  To delete (${#stale[@]} stale version(s)):"
		stale_paths=()
		for v in "${stale[@]}"; do
			path="$NVM_NODE_DIR/$v"
			stale_paths+=("$path")
			echo -e "    - $v  ($(path_size "$path"))"
		done
		estimated_bytes=$(estimate_deletion_bytes "${stale_paths[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"

		if confirm "  Delete stale Node versions?"; then
			for v in "${stale[@]}"; do
				rm -rf "${NVM_NODE_DIR:?}/$v"
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Deleted ${#stale[@]} stale Node version(s) (deletion estimate: $estimated_size)${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 24. node_modules — stale GitHub projects ─────────────────────────────────

print_header "node_modules — stale GitHub projects"

GITHUB_DIR="$HOME/Documents/GitHub"
STALE_DAYS=30

if [[ ! -d "$GITHUB_DIR" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $GITHUB_DIR${RESET}"
else
	mapfile -t stale_dirs < <(
		find "$GITHUB_DIR" -mindepth 2 -maxdepth 2 -name "node_modules" -type d \
			| while read -r nm; do
				proj=$(dirname "$nm")
				last=$(find "$proj" -maxdepth 1 -newer /dev/null -not -path "$nm" \
					-not -name "node_modules" -printf "%T@\n" 2>/dev/null \
					| sort -rn | head -1)
				[[ -z "$last" ]] && continue
				age=$(python3 -c "import time; print(int((time.time() - ${last}) / 86400))" 2>/dev/null)
				if [[ "$age" -ge "$STALE_DAYS" ]]; then
					echo "$nm"
				fi
			done
	)

	if [[ "${#stale_dirs[@]}" -eq 0 ]]; then
		echo -e "  No node_modules older than ${STALE_DAYS} days found."
	else
		estimated_bytes=$(estimate_deletion_bytes "${stale_dirs[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		echo -e "  Found ${#stale_dirs[@]} stale node_modules:"
		for nm in "${stale_dirs[@]}"; do
			echo -e "    - $(dirname "$nm" | xargs basename)  ($(path_size "$nm"))"
		done
		print_deletion_estimate "$estimated_bytes"

		if confirm "  Delete all stale node_modules?"; then
			for nm in "${stale_dirs[@]}"; do
				rm -rf "$nm"
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Deleted ${#stale_dirs[@]} node_modules folder(s) (deletion estimate: $estimated_size)${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 25. Gradle caches ────────────────────────────────────────────────────────

delete_folder \
	"Gradle caches" \
	"$HOME/.gradle/caches" \
	"Version caches, downloaded deps, JAR cache, build outputs. Fully rebuilt on next Gradle build."

# ── 26. AWS CLI — old versions ───────────────────────────────────────────────

print_header "AWS CLI — old versions"

AWS_CLI_DIR="/usr/local/aws-cli/v2"

if [[ ! -d "$AWS_CLI_DIR" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $AWS_CLI_DIR${RESET}"
else
	mapfile -t versions < <(ls -1 "$AWS_CLI_DIR" | grep -v '^current$' | sort -V -r)
	count="${#versions[@]}"

	if [[ "$count" -le 1 ]]; then
		echo -e "  Only one version present, nothing to delete."
	else
		newest="${versions[0]}"
		old_versions=("${versions[@]:1}")
		old_version_paths=()
		echo -e "  Keeping : ${BOLD}$newest${RESET}"
		echo -e "  To delete (${#old_versions[@]} older versions):"
		for v in "${old_versions[@]}"; do
			path="$AWS_CLI_DIR/$v"
			old_version_paths+=("$path")
			echo -e "    - $v  ($(path_size "$path"))"
		done
		estimated_bytes=$(estimate_deletion_bytes "${old_version_paths[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"

		if confirm "  Delete older versions? (requires sudo)"; then
			aws_deleted=0
			aws_bytes=0

			for v in "${old_versions[@]}"; do
				# Measured before the removal, and the status checked after it.
				# Unguarded, a refused sudo took the whole walkthrough down with
				# it under set -e: this is section 26 of 47, and a run that could
				# not elevate here never reached the nineteen sections after it,
				# with nothing on screen to say why.
				aws_version_bytes=$(estimate_deletion_bytes "$AWS_CLI_DIR/$v")

				if sudo rm -rf "${AWS_CLI_DIR:?}/$v"; then
					aws_deleted=$(( aws_deleted + 1 ))
					aws_bytes=$(( aws_bytes + aws_version_bytes ))
				else
					echo -e "${YELLOW}  sudo refused, left alone: $v${RESET}"
				fi
			done

			# Only what was really deleted reaches the total, so the summary
			# cannot claim 831M that sudo declined to free.
			if (( aws_deleted > 0 )); then
				record_path_cleanup "$aws_bytes"
				echo -e "  ${GREEN}✓ Deleted $aws_deleted older version(s) (deletion estimate: $(format_bytes "$aws_bytes"))${RESET}"
			else
				echo -e "${YELLOW}  Nothing was deleted.${RESET}"
			fi
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 27. GHCup — old GHC versions ────────────────────────────────────────────

print_header "GHCup — old GHC versions"

GHCUP_GHC_DIR="$HOME/.ghcup/ghc"

if [[ ! -d "$GHCUP_GHC_DIR" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $GHCUP_GHC_DIR${RESET}"
else
	mapfile -t ghc_versions < <(ls -1t "$GHCUP_GHC_DIR")
	count="${#ghc_versions[@]}"

	if [[ "$count" -le 1 ]]; then
		echo -e "  Only one GHC version present, nothing to delete."
	else
		newest="${ghc_versions[0]}"
		old_versions=("${ghc_versions[@]:1}")
		old_version_paths=()
		echo -e "  Keeping : ${BOLD}$newest${RESET}"
		echo -e "  To delete (${#old_versions[@]} older version(s)):"
		for v in "${old_versions[@]}"; do
			path="$GHCUP_GHC_DIR/$v"
			old_version_paths+=("$path")
			echo -e "    - $v  ($(path_size "$path"))"
		done
		estimated_bytes=$(estimate_deletion_bytes "${old_version_paths[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"

		if confirm "  Delete older GHC versions?"; then
			for v in "${old_versions[@]}"; do
				ghcup rm ghc "$v" 2>&1 | grep -E "Info|Error" || true
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Deleted ${#old_versions[@]} older GHC version(s) (deletion estimate: $estimated_size)${RESET}"
			echo -e "  ${YELLOW}  Note: clean up cabal store at ~/.cabal/store if no longer needed${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 28. HLS lib — unused GHC version builds ──────────────────────────────────

print_header "HLS lib — unused GHC version builds"

GHCUP_HLS_DIR="$HOME/.ghcup/hls"
# Section 27 sets this as well. Defaulted rather than read, so this section
# stands on its own under --only; the full run still uses 27's value.
GHCUP_GHC_DIR="${GHCUP_GHC_DIR:-$HOME/.ghcup/ghc}"

if [[ ! -d "$GHCUP_HLS_DIR" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $GHCUP_HLS_DIR${RESET}"
else
	stale_hls_libs=()
	for hls_ver_dir in "$GHCUP_HLS_DIR"/*/; do
		hls_ver=$(basename "$hls_ver_dir")
		lib_dir="$hls_ver_dir/lib/haskell-language-server-${hls_ver}/lib"
		[[ ! -d "$lib_dir" ]] && continue
		for ghc_lib_dir in "$lib_dir"/*/; do
			ghc_ver=$(basename "$ghc_lib_dir")
			if [[ ! -d "$GHCUP_GHC_DIR/$ghc_ver" ]]; then
				stale_hls_libs+=("$ghc_lib_dir")
			fi
		done
	done

	if [[ "${#stale_hls_libs[@]}" -eq 0 ]]; then
		echo -e "  No unused HLS lib builds found."
	else
		echo -e "  HLS builds for GHC versions no longer installed (${#stale_hls_libs[@]}):"
		for d in "${stale_hls_libs[@]}"; do
			echo -e "    - $(basename "$d")  ($(path_size "$d"))  $d"
		done
		estimated_bytes=$(estimate_deletion_bytes "${stale_hls_libs[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"

		if confirm "  Delete unused HLS lib builds?"; then
			for d in "${stale_hls_libs[@]}"; do
				rm -rf "$d"
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Deleted ${#stale_hls_libs[@]} unused HLS lib build(s) (deletion estimate: $estimated_size)${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 29. mpbarbosa.com backups — keep only most recent ────────────────────────

print_header "mpbarbosa.com — old backups"

MPBARBOSA_BACKUPS_DIR="$HOME/Documents/GitHub/mpbarbosa.com/.backups"

if [[ ! -d "$MPBARBOSA_BACKUPS_DIR" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $MPBARBOSA_BACKUPS_DIR${RESET}"
else
	mapfile -t backups < <(ls -1t "$MPBARBOSA_BACKUPS_DIR")
	count="${#backups[@]}"

	if [[ "$count" -le 1 ]]; then
		echo -e "  Only one backup present, nothing to delete."
	else
		newest="${backups[0]}"
		old_backups=("${backups[@]:1}")
		old_backup_paths=()
		echo -e "  Keeping : ${BOLD}$newest${RESET}"
		echo -e "  To delete (${#old_backups[@]} older backup(s)):"
		for b in "${old_backups[@]}"; do
			path="$MPBARBOSA_BACKUPS_DIR/$b"
			old_backup_paths+=("$path")
			echo -e "    - $b  ($(path_size "$path"))"
		done
		estimated_bytes=$(estimate_deletion_bytes "${old_backup_paths[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"

		if confirm "  Delete older backups?"; then
			for b in "${old_backups[@]}"; do
				rm -rf "${MPBARBOSA_BACKUPS_DIR:?}/$b"
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Deleted ${#old_backups[@]} older backup(s) (deletion estimate: $estimated_size)${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 30. Docker — all containers, images, and volumes ─────────────────────────

print_header "Docker — all containers, images, and volumes"

if ! command -v docker &>/dev/null; then
	echo -e "${YELLOW}  docker command not found, skipping.${RESET}"
elif ! docker info &>/dev/null; then
	echo -e "${YELLOW}  Cannot reach the Docker daemon (not running, or needs sudo), skipping.${RESET}"
else
	container_count=$(docker ps -aq 2>/dev/null | grep -c . || true)
	image_count=$(docker images -aq 2>/dev/null | grep -c . || true)
	volume_count=$(docker volume ls -q 2>/dev/null | grep -c . || true)

	if (( container_count == 0 && image_count == 0 && volume_count == 0 )); then
		echo -e "  No Docker containers, images, or volumes present, nothing to delete."
	else
		docker_bytes=$(docker_storage_bytes)
		docker_size=$(format_bytes "$docker_bytes")
		echo -e "  ${RED}${BOLD}Removes ALL Docker data — not just unused items:${RESET}"
		echo -e "    - Containers : ${BOLD}$container_count${RESET} (running ones are force-stopped)"
		echo -e "    - Images     : ${BOLD}$image_count${RESET}"
		echo -e "    - Volumes    : ${BOLD}$volume_count${RESET} (data inside them is lost permanently)"
		echo -e "    - Build cache and unused networks"
		print_deletion_estimate "$docker_bytes"

		if confirm "  Remove ALL Docker containers, images, and volumes?"; then
			ids=$(docker ps -aq 2>/dev/null);     [[ -n "$ids" ]] && docker rm -f $ids        >/dev/null 2>&1 || true
			ids=$(docker images -aq 2>/dev/null);  [[ -n "$ids" ]] && docker rmi -f $ids       >/dev/null 2>&1 || true
			ids=$(docker volume ls -q 2>/dev/null); [[ -n "$ids" ]] && docker volume rm -f $ids >/dev/null 2>&1 || true
			docker system prune -a --volumes -f >/dev/null 2>&1 || true
			record_path_cleanup "$docker_bytes"
			echo -e "  ${GREEN}✓ Removed all Docker containers, images, and volumes (deletion estimate: $docker_size)${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 31. Cargo temporary files in GitHub projects ─────────────────────────────

print_header "Cargo temporary files in GitHub projects"

# Section 24 sets this as well. Defaulted rather than read, so this section
# stands on its own under --only; the full run still uses 24's value.
GITHUB_DIR="${GITHUB_DIR:-$HOME/Documents/GitHub}"

if [[ ! -d "$GITHUB_DIR" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $GITHUB_DIR${RESET}"
else
	# Only inside a Cargo build. This once matched the two names anywhere under
	# GITHUB_DIR, which would have offered a project's own deps/ sources too.
	mapfile -t temp_dirs < <(collect_cargo_temp_dirs)

	if [[ "${#temp_dirs[@]}" -eq 0 ]]; then
		echo -e "  No Cargo temporary directories found."
	else
		estimated_bytes=$(estimate_deletion_bytes "${temp_dirs[@]}")
		echo -e "  Found ${#temp_dirs[@]} temporary directories:"
		for d in "${temp_dirs[@]}"; do
			echo -e "    - $d  ($(path_size "$d"))"
		done
		print_deletion_estimate "$estimated_bytes"

		if confirm "  Delete all temporary directories?"; then
			removed_temp_dirs=0
			temp_dir_bytes=0
			for d in "${temp_dirs[@]}"; do
				temp_dir_size_bytes=$(estimate_deletion_bytes "$d")
				if rm -rf -- "$d"; then
					removed_temp_dirs=$(( removed_temp_dirs + 1 ))
					temp_dir_bytes=$(( temp_dir_bytes + temp_dir_size_bytes ))
				else
					echo -e "${YELLOW}  Could not delete completely: $d${RESET}"
				fi
			done

			if (( removed_temp_dirs > 0 )); then
				record_path_cleanup "$temp_dir_bytes"
				echo -e "  ${GREEN}✓ Deleted $removed_temp_dirs temporary directory(s) (deletion estimate: $(format_bytes "$temp_dir_bytes"))${RESET}"
			else
				echo -e "${YELLOW}  Nothing was deleted.${RESET}"
			fi
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 32. Claude Code — orphaned project state ─────────────────────────────────

print_header "Claude Code — orphaned project state"

mapfile -t orphan_projects < <(collect_orphan_claude_projects)

if [[ "${#orphan_projects[@]}" -eq 0 ]]; then
	echo -e "  No orphaned project state found."
else
	echo -e "  Orphaned project state (${#orphan_projects[@]}) — the recorded project directory is gone:"
	for d in "${orphan_projects[@]}"; do
		echo -e "    - $(basename "$d")  ($(path_size "$d"))"
	done
	estimated_bytes=$(estimate_deletion_bytes "${orphan_projects[@]}")
	estimated_size=$(format_bytes "$estimated_bytes")
	print_deletion_estimate "$estimated_bytes"
	echo -e "  Note : removes transcripts and session state permanently. Folders holding"
	echo -e "         memory/ notes, and folders with no transcript, are never listed here."

	if confirm "  Delete orphaned project state?"; then
		for d in "${orphan_projects[@]}"; do
			# `--` matters: these folder names begin with '-', so a bare argument
			# would be parsed as options by rm.
			rm -rf -- "$d"
		done
		record_path_cleanup "$estimated_bytes"
		echo -e "  ${GREEN}✓ Deleted orphaned project state for ${#orphan_projects[@]} project(s) (deletion estimate: $estimated_size)${RESET}"
	else
		echo -e "  Skipped."
	fi
fi

# ── 33. Zed — npm cache for its bundled Node ─────────────────────────────────

delete_folder \
	"Zed npm cache" \
	"$HOME/.local/share/zed/node/cache" \
	"npm cache_dir for the Node that Zed runs language servers and agent servers with: _cacache tarballs plus one _npx install tree per package version. Re-downloaded on demand. Zed's own extensions, languages, and db folders are untouched."

# ── 34. Cursor HTTP cache ────────────────────────────────────────────────────

delete_folder \
	"Cursor HTTP cache" \
	"$HOME/.config/Cursor/Cache" \
	"Electron/Chromium HTTP cache for the editor UI and webviews. Rebuilt on next launch. Close Cursor first."

# ── 35. Cursor cached extension VSIXs ───────────────────────────────────────

delete_folder \
	"Cursor cached extension VSIXs" \
	"$HOME/.config/Cursor/CachedExtensionVSIXs" \
	"Downloaded VSIX packages. Pure download cache — re-fetched by Cursor on demand."

# ── 36. VS Code / Cursor CachedData ─────────────────────────────────────────

delete_folder \
	"VS Code CachedData" \
	"$HOME/.config/Code/CachedData" \
	"V8 code cache: compiled bytecode for the editor's own JavaScript, keyed by build. Stale entries are never collected when a build is replaced. Regenerated on next launch, which is slower once."

delete_folder \
	"Cursor CachedData" \
	"$HOME/.config/Cursor/CachedData" \
	"Same V8 code cache as VS Code's, for Cursor's builds. Regenerated on next launch, which is slower once."

# ── 37. Cursor WorkspaceStorage — orphaned entries + vscdb backups ──────────

clean_workspace_storage \
	"Cursor WorkspaceStorage — orphaned entries" \
	"$HOME/.config/Cursor/User/workspaceStorage"

# ── 38. Cursor snapshots — abandoned temp packfiles ─────────────────────────

print_header "Cursor snapshots — abandoned temp packfiles"

mapfile -t cursor_temp_packs < <(collect_stale_cursor_snapshot_temp_packs)

if [[ "${#cursor_temp_packs[@]}" -eq 0 ]]; then
	echo -e "  No abandoned temp packfiles found."
else
	echo -e "  Abandoned temp packfiles (${#cursor_temp_packs[@]}) — left behind by interrupted repacks:"
	for f in "${cursor_temp_packs[@]}"; do
		echo -e "    - $(basename "$f")  ($(path_size "$f"))"
	done
	estimated_bytes=$(estimate_deletion_bytes "${cursor_temp_packs[@]}")
	estimated_size=$(format_bytes "$estimated_bytes")
	print_deletion_estimate "$estimated_bytes"
	echo -e "  Note : git can only reach a pack through a matching .idx, which these"
	echo -e "         never got, so no checkpoint is stored in them. Only files a day"
	echo -e "         or more old are listed, leaving a running repack untouched, and"
	echo -e "         the real history (pack-*.pack with its .idx) is left alone."

	if confirm "  Delete abandoned temp packfiles?"; then
		for f in "${cursor_temp_packs[@]}"; do
			rm -f "$f"
		done
		record_path_cleanup "$estimated_bytes"
		echo -e "  ${GREEN}✓ Deleted ${#cursor_temp_packs[@]} abandoned temp packfile(s) (deletion estimate: $estimated_size)${RESET}"
	else
		echo -e "  Skipped."
	fi
fi

# ── 39. Android emulator — Quick Boot snapshots ─────────────────────────────

print_header "Android emulator — Quick Boot snapshots"

AVD_DIR="$HOME/.android/avd"

if [[ ! -d "$AVD_DIR" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $AVD_DIR${RESET}"
elif android_emulator_running; then
	echo -e "${YELLOW}  An emulator is running — leaving snapshots alone.${RESET}"
else
	mapfile -t avd_snapshot_dirs < <(collect_avd_quickboot_snapshots)

	if [[ "${#avd_snapshot_dirs[@]}" -eq 0 ]]; then
		echo -e "  No Quick Boot snapshots found."
	else
		echo -e "  Quick Boot snapshots (${#avd_snapshot_dirs[@]} AVD(s)):"
		for d in "${avd_snapshot_dirs[@]}"; do
			avd_name=$(basename "$(dirname "$d")")
			echo -e "    - ${avd_name%.avd}  ($(path_size "$d"))"
		done
		estimated_bytes=$(estimate_deletion_bytes "${avd_snapshot_dirs[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"
		echo -e "  Note : the next launch of each device cold boots instead of resuming."
		echo -e "         The device itself is kept — its userdata image, installed apps,"
		echo -e "         debug.keystore and adbkey are never touched."

		if confirm "  Delete Quick Boot snapshots?"; then
			for d in "${avd_snapshot_dirs[@]}"; do
				rm -rf "$d"
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Deleted snapshots for ${#avd_snapshot_dirs[@]} AVD(s) (deletion estimate: $estimated_size)${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 40. Android SDK repository cache ────────────────────────────────────────

delete_folder \
	"Android SDK repository cache" \
	"$HOME/.android/cache" \
	"Downloaded sdkbin-*.xml package manifests for the SDK Manager. Re-fetched on next SDK check."

# ── 41. cursor-agent — old versions + abandoned installs ────────────────────

print_header "cursor-agent — old versions and abandoned installs"

CURSOR_AGENT_DIR="$HOME/.local/share/cursor-agent/versions"

if [[ ! -d "$CURSOR_AGENT_DIR" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $CURSOR_AGENT_DIR${RESET}"
elif ! readlink -e "$HOME/.local/bin/cursor-agent" >/dev/null 2>&1; then
	echo -e "${YELLOW}  Cannot tell which version is in use (no launcher symlink), skipping.${RESET}"
else
	mapfile -t agent_versions < <(collect_stale_cursor_agent_versions)

	if [[ "${#agent_versions[@]}" -eq 0 ]]; then
		echo -e "  Only the version in use is present, nothing to delete."
	else
		echo -e "  Keeping : $(basename "$(dirname "$(readlink -e "$HOME/.local/bin/cursor-agent")")") (launcher symlink target)"
		echo -e "  To delete (${#agent_versions[@]}):"
		for d in "${agent_versions[@]}"; do
			echo -e "    - $(basename "$d")  ($(path_size "$d"))"
		done
		estimated_bytes=$(estimate_deletion_bytes "${agent_versions[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"
		echo -e "  Note : any version a running cursor-agent is executing from is kept"
		echo -e "         too, so an agent started before an update is never cut off. A"
		echo -e "         .<version> entry is a staging directory an install left behind;"
		echo -e "         those are listed only once a day old, so an install in progress"
		echo -e "         keeps its own."

		if confirm "  Delete old cursor-agent versions?"; then
			for d in "${agent_versions[@]}"; do
				rm -rf "$d"
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Deleted ${#agent_versions[@]} cursor-agent directory(s) (deletion estimate: $estimated_size)${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 42. uv — superseded cache buckets ───────────────────────────────────────

print_header "uv — superseded cache buckets"

UV_CACHE_PATH="${UV_CACHE_DIR:-$HOME/.cache/uv}"

if [[ ! -d "$UV_CACHE_PATH" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $UV_CACHE_PATH${RESET}"
else
	mapfile -t uv_buckets < <(collect_superseded_uv_cache_buckets)

	if [[ "${#uv_buckets[@]}" -eq 0 ]]; then
		echo -e "  Only the buckets this uv reads are present, nothing to delete."
	else
		echo -e "  To delete (${#uv_buckets[@]}):"
		for d in "${uv_buckets[@]}"; do
			echo -e "    - $(basename "$d")  ($(path_size "$d"))"
		done
		estimated_bytes=$(estimate_deletion_bytes "${uv_buckets[@]}")
		estimated_size=$(format_bytes "$estimated_bytes")
		print_deletion_estimate "$estimated_bytes"
		echo -e "  Note : uv bumps a bucket's -vN suffix when that bucket's layout"
		echo -e "         changes and never reads the older suffix again. The highest"
		echo -e "         suffix in each family is kept, so every bucket this uv uses"
		echo -e "         stays — archive-v0, the unpacked package content, included."

		if confirm "  Delete superseded uv cache buckets?"; then
			for d in "${uv_buckets[@]}"; do
				rm -rf "$d"
			done
			record_path_cleanup "$estimated_bytes"
			echo -e "  ${GREEN}✓ Deleted ${#uv_buckets[@]} superseded bucket(s) (deletion estimate: $estimated_size)${RESET}"
		else
			echo -e "  Skipped."
		fi
	fi
fi

# ── 43. uv — package cache ──────────────────────────────────────────────────

print_header "uv — package cache"

UV_CACHE_PATH="${UV_CACHE_DIR:-$HOME/.cache/uv}"

if ! command -v uv &>/dev/null; then
	echo -e "${YELLOW}  uv command not found, skipping.${RESET}"
elif [[ ! -d "$UV_CACHE_PATH" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $UV_CACHE_PATH${RESET}"
else
	uv_bytes=$(uv_reclaimable_archive_bytes)
	uv_size=$(format_bytes "$uv_bytes")
	echo -e "  Path : ${BOLD}$UV_CACHE_PATH${RESET}"
	echo -e "  ${RED}${BOLD}Evicts the whole cache — every bucket, not just unused entries.${RESET}"
	print_deletion_estimate "$uv_bytes"
	echo -e "  Note : installed virtualenvs keep working. uv installs by hardlinking"
	echo -e "         out of archive-v0, so the cached file and the installed file are"
	echo -e "         one inode, and dropping the cache link leaves the data in place."
	echo -e "         That is also why this estimate sits far below what du reports for"
	echo -e "         the cache: blocks a virtualenv still links are left out, because"
	echo -e "         deleting the cache does not free them. The next resolve"
	echo -e "         re-downloads what it needs; nothing installed is lost."

	if confirm "  Evict the whole uv cache?"; then
		if uv cache clean >/dev/null 2>&1; then
			record_path_cleanup "$uv_bytes"
			echo -e "  ${GREEN}✓ Evicted the uv cache (deletion estimate: $uv_size)${RESET}"
		else
			echo -e "${YELLOW}  uv cache clean failed, nothing was deleted.${RESET}"
		fi
	else
		echo -e "  Skipped."
	fi
fi

# ── 44. Claude Code — finished worktrees ────────────────────────────────────

print_header "Claude Code — finished worktrees"

mapfile -t stale_worktrees < <(collect_stale_claude_worktrees)

if [[ "${#stale_worktrees[@]}" -eq 0 ]]; then
	if [[ -z "$(running_process_cwds)" ]]; then
		# Nothing is offered in this state, and a bare "none found" would read as
		# a clean bill of health rather than a check that could not be made.
		echo -e "${YELLOW}  Could not read any process's working directory from /proc, so a"
		echo -e "  running session cannot be ruled out. No worktrees are offered.${RESET}"
	else
		echo -e "  No finished worktrees found."
	fi
else
	echo -e "  Finished worktrees (${#stale_worktrees[@]}) — clean, pushed, idle, nothing running inside:"
	for d in "${stale_worktrees[@]}"; do
		echo -e "    - ${d#"$HOME"/}  ($(path_size "$d"))"
	done
	estimated_bytes=$(estimate_deletion_bytes "${stale_worktrees[@]}")
	estimated_size=$(format_bytes "$estimated_bytes")
	print_deletion_estimate "$estimated_bytes"
	echo -e "  Note : removed with 'git worktree remove', never rm -rf, so the"
	echo -e "         registration goes with the directory. A worktree deleted by hand"
	echo -e "         leaves an entry behind in 'git worktree list' that someone else"
	echo -e "         has to clear. Branches are left alone — they cost no disk, and"
	echo -e "         the commits are on origin either way. A worktree with a modified"
	echo -e "         or untracked file, with a commit that is not on origin, with a"
	echo -e "         process inside it, or touched in the last ${WORKTREE_IDLE_DAYS:-14} days, is"
	echo -e "         never listed above."

	if confirm "  Remove finished worktrees?"; then
		removed_worktrees=0
		worktree_bytes=0

		for d in "${stale_worktrees[@]}"; do
			# Re-measured per worktree, immediately before the removal. The list
			# above was taken before a prompt that may have sat unanswered for an
			# hour, and a session can have moved into one of these since.
			if path_has_running_process "$d" || ! worktree_is_disposable "$d"; then
				echo -e "${YELLOW}  Changed since the estimate, left alone: $d${RESET}"
				continue
			fi

			main_checkout=$(worktree_main_checkout "$d")
			if [[ -z "$main_checkout" ]]; then
				echo -e "${YELLOW}  Could not find the main checkout, left alone: $d${RESET}"
				continue
			fi

			worktree_size_bytes=$(estimate_deletion_bytes "$d")

			if git -C "$main_checkout" worktree remove "$d" >/dev/null 2>&1; then
				removed_worktrees=$(( removed_worktrees + 1 ))
				worktree_bytes=$(( worktree_bytes + worktree_size_bytes ))
			else
				echo -e "${YELLOW}  git worktree remove refused, left alone: $d${RESET}"
			fi
		done

		if (( removed_worktrees > 0 )); then
			record_path_cleanup "$worktree_bytes"
			echo -e "  ${GREEN}✓ Removed $removed_worktrees worktree(s) (deletion estimate: $(format_bytes "$worktree_bytes"))${RESET}"
		else
			echo -e "${YELLOW}  Nothing was removed.${RESET}"
		fi
	else
		echo -e "  Skipped."
	fi
fi

# ── 45. Snap — disabled revisions ───────────────────────────────────────────

print_header "Snap — disabled revisions"

mapfile -t disabled_snaps < <(collect_disabled_snap_revisions)

if ! command -v snap >/dev/null 2>&1; then
	echo -e "${YELLOW}  snap command not found, skipping.${RESET}"
elif [[ "${#disabled_snaps[@]}" -eq 0 ]]; then
	echo -e "  No disabled snap revisions found."
else
	disabled_snap_files=()
	echo -e "  Disabled revisions (${#disabled_snaps[@]}) — kept only for 'snap revert':"
	for entry in "${disabled_snaps[@]}"; do
		read -r snap_name snap_rev snap_file <<<"$entry"
		disabled_snap_files+=("$snap_file")
		echo -e "    - $snap_name r$snap_rev  ($(format_bytes "$(snap_files_bytes "$snap_file")"))"
	done
	estimated_bytes=$(snap_files_bytes "${disabled_snap_files[@]}")
	print_deletion_estimate "$estimated_bytes"
	echo -e "  Note : removed with 'snap remove --revision', never rm, so snapd drops"
	echo -e "         the mount and its own record along with the file. The current"
	echo -e "         revision of every snap stays. 'snap revert' stops working for"
	echo -e "         these snaps until their next refresh brings a new old revision."

	if confirm "  Remove disabled snap revisions? (requires sudo)"; then
		removed_snaps=0
		snap_bytes=0

		for entry in "${disabled_snaps[@]}"; do
			read -r snap_name snap_rev snap_file <<<"$entry"
			# Measured before the removal, and each status checked on its own:
			# a refused sudo, or snapd busy with a refresh, must not end the run.
			snap_rev_bytes=$(snap_files_bytes "$snap_file")

			if sudo snap remove "$snap_name" --revision="$snap_rev" >/dev/null; then
				removed_snaps=$(( removed_snaps + 1 ))
				snap_bytes=$(( snap_bytes + snap_rev_bytes ))
			else
				echo -e "${YELLOW}  snap remove refused, left alone: $snap_name r$snap_rev${RESET}"
			fi
		done

		if (( removed_snaps > 0 )); then
			record_path_cleanup "$snap_bytes"
			echo -e "  ${GREEN}✓ Removed $removed_snaps disabled revision(s) (deletion estimate: $(format_bytes "$snap_bytes"))${RESET}"
		else
			echo -e "${YELLOW}  Nothing was removed.${RESET}"
		fi
	else
		echo -e "  Skipped."
	fi
fi

# ── 46. Cursor snapshots — idle stores ──────────────────────────────────────

print_header "Cursor snapshots — idle stores"

cursor_state=0
cursor_running_state || cursor_state=$?
mapfile -t idle_cursor_stores < <(collect_idle_cursor_snapshot_stores)

if [[ ! -d "$HOME/.config/Cursor/snapshots/stores" ]]; then
	echo -e "${YELLOW}  Not found, skipping: $HOME/.config/Cursor/snapshots/stores${RESET}"
elif [[ "$cursor_state" -eq 0 ]]; then
	echo -e "${YELLOW}  Cursor is running — leaving its snapshot stores alone.${RESET}"
elif [[ "$cursor_state" -ne 1 ]]; then
	echo -e "${YELLOW}  Could not read any process's executable from /proc, so a running"
	echo -e "  Cursor cannot be ruled out. No stores are offered.${RESET}"
elif [[ "${#idle_cursor_stores[@]}" -eq 0 ]]; then
	echo -e "  No idle snapshot stores found."
else
	echo -e "  Snapshot stores (${#idle_cursor_stores[@]}) not written to in ${CURSOR_STORE_IDLE_DAYS:-30} days:"
	for d in "${idle_cursor_stores[@]}"; do
		store_names=$(cursor_store_top_names "$d")
		store_written=$(date -d "@$(stat -c %Y "$d" 2>/dev/null || echo 0)" +%Y-%m-%d 2>/dev/null || echo unknown)
		echo -e "    - $(basename "$d")  ($(path_size "$d"), last written $store_written)"
		# printf: a folder name is data, and echo -e would expand its backslashes.
		printf '        holds: %s\n' "${store_names:-unknown}"
	done
	estimated_bytes=$(estimate_deletion_bytes "${idle_cursor_stores[@]}")
	print_deletion_estimate "$estimated_bytes"
	echo -e "  Note : these are Cursor's checkpoints, not a cache. Deleting a store"
	echo -e "         gives up rolling back Cursor's edits in that folder. The folder"
	echo -e "         itself is not touched. 'holds' lists the folder's top-level"
	echo -e "         names, since a store does not record which folder it came from."

	if confirm "  Delete idle snapshot stores?"; then
		removed_stores=0
		store_bytes=0

		for d in "${idle_cursor_stores[@]}"; do
			# Asked again right before each deletion: Cursor may have been opened
			# while the prompt above sat unanswered.
			cursor_state=0
			cursor_running_state || cursor_state=$?
			if [[ "$cursor_state" -ne 1 ]] \
				|| ! cursor_store_is_idle "$d" "${CURSOR_STORE_IDLE_DAYS:-30}"; then
				echo -e "${YELLOW}  Changed since the estimate, left alone: $(basename "$d")${RESET}"
				continue
			fi

			store_size_bytes=$(estimate_deletion_bytes "$d")

			if rm -rf "$d"; then
				removed_stores=$(( removed_stores + 1 ))
				store_bytes=$(( store_bytes + store_size_bytes ))
			else
				echo -e "${YELLOW}  Could not delete completely: $d${RESET}"
			fi
		done

		if (( removed_stores > 0 )); then
			record_path_cleanup "$store_bytes"
			echo -e "  ${GREEN}✓ Deleted $removed_stores snapshot store(s) (deletion estimate: $(format_bytes "$store_bytes"))${RESET}"
		else
			echo -e "${YELLOW}  Nothing was deleted.${RESET}"
		fi
	else
		echo -e "  Skipped."
	fi
fi

# ── 47. Cargo — idle target folders ─────────────────────────────────────────

print_header "Cargo — idle target folders"

mapfile -t idle_cargo_targets < <(collect_idle_cargo_targets)

if [[ "${#idle_cargo_targets[@]}" -eq 0 ]]; then
	if [[ -z "$(running_process_cwds)" || -z "$(running_process_exes)" ]]; then
		echo -e "${YELLOW}  Could not read running processes from /proc, so a program running"
		echo -e "  from a build cannot be ruled out. No target folders are offered.${RESET}"
	else
		echo -e "  No idle Cargo target folders found."
	fi
else
	echo -e "  Cargo target folders (${#idle_cargo_targets[@]}) not written to in ${CARGO_TARGET_IDLE_DAYS:-30} days:"
	for d in "${idle_cargo_targets[@]}"; do
		bundle_note=""
		# The second glob is a --target build, which adds a <triple>/ level.
		for bundle in "$d"/*/bundle "$d"/*/*/bundle; do
			[[ -d "$bundle" ]] && bundle_note=", holds built installers"
		done
		# printf: a path is data, and echo -e would expand its backslashes.
		printf '    - %s  (%s%s)\n' "${d#"$HOME"/}" "$(path_size "$d")" "$bundle_note"
	done
	estimated_bytes=$(estimate_deletion_bytes "${idle_cargo_targets[@]}")
	print_deletion_estimate "$estimated_bytes"
	echo -e "  Note : Cargo's build output. The next build of each project starts from"
	echo -e "         scratch. Copy any installer you want to keep out of bundle/ first."

	if confirm "  Delete idle Cargo target folders?"; then
		removed_targets=0
		target_bytes=0

		for d in "${idle_cargo_targets[@]}"; do
			# Asked again right before each deletion: a build or the program itself
			# may have started while the prompt above sat unanswered.
			if ! cargo_target_is_idle "$d" "${CARGO_TARGET_IDLE_DAYS:-30}" \
				|| cargo_target_in_use "$d"; then
				printf '  Changed since the estimate, left alone: %s\n' "$d"
				continue
			fi

			target_size_bytes=$(estimate_deletion_bytes "$d")

			if rm -rf -- "$d"; then
				removed_targets=$(( removed_targets + 1 ))
				target_bytes=$(( target_bytes + target_size_bytes ))
			else
				printf '  Could not delete completely: %s\n' "$d"
			fi
		done

		if (( removed_targets > 0 )); then
			record_path_cleanup "$target_bytes"
			echo -e "  ${GREEN}✓ Deleted $removed_targets target folder(s) (deletion estimate: $(format_bytes "$target_bytes"))${RESET}"
		else
			echo -e "${YELLOW}  Nothing was deleted.${RESET}"
		fi
	else
		echo -e "  Skipped."
	fi
fi

# ── summary ───────────────────────────────────────────────────────────────────

print_cleanup_summary

read -rp "Press Enter to exit..."