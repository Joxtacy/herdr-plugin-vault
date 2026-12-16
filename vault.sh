#!/usr/bin/env bash
# Vault: pick a past Claude Code session, resume it in a new herdr tab.
set -euo pipefail

ROOT="${CLAUDE_PROJECTS_DIR:-$HOME/.claude/projects}"
SELF=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")
# The text index for message search, per transcript: <id>.txt holds the messages for
# the preview, <id>.lc the same lowercased for searching. macOS grep -i is ~2x slower
# than a plain match, and lowercasing once at index time makes every keystroke cheaper.
INDEX="${XDG_CACHE_HOME:-$HOME/.cache}/herdr-vault/text"

# What goes in the index: the text you and Claude wrote, one message per record. Tool
# calls and tool output are left out: they are ~99% of a transcript and would make
# almost any word match almost every session. Records starting with "<" are injected
# wrappers (commands, reminders), not something you typed. Parsed leniently (-R and
# fromjson?) because a live session's last line can be half-written.
# shellcheck disable=SC2016 # $c is jq's, not the shell's.
INDEX_JQ='fromjson? | select(.type == "user" or .type == "assistant")
	| (.message.content // "") as $c
	| if ($c | type) == "string" then $c
		else ([$c[]? | select(.type? == "text") | .text] | join(" ")) end
	| select(. != "" and (startswith("<") | not))'

# GNU and BSD stat disagree on flags, and BSD-style `stat -f` under GNU does not fail
# cleanly: it prints filesystem info for the file before erroring. Detect once instead
# of trying one and falling back. GNU coreutils on a Mac takes the GNU branch.
if stat -c %Y / >/dev/null 2>&1; then
	mtimes() { stat -c '%Y %n' "$@"; }
else
	mtimes() { stat -f '%m %N' "$@"; }
fi
mtime() { mtimes "$1" | cut -d' ' -f1; }

age() {
	local now d
	now=$(date +%s)
	d=$((now - $1))
	if [ $d -lt 3600 ]; then echo "$((d / 60))m"
	elif [ $d -lt 86400 ]; then echo "$((d / 3600))h"
	else echo "$((d / 86400))d"
	fi
}

# One TSV row per transcript: mtime, display, path, id, cwd, title, branch.
# The picker shows only the display; the rest rides along as hidden fzf fields.
# Title priority: your /rename, then Claude's own title, then your first prompt.
# ponytail: only the first few "user" records, the first "ai-title" record and the last
# 64KB (for renames) are read. Reading whole files is ~50x slower. Claude's title almost
# never changes after it is first written. A rename can land anywhere and the latest one
# wins, but Claude keeps re-writing it as the session goes on, so the tail holds it.
row() {
	local f=$1 id users title renamed cwd ts gone=0
	[ -f "$f" ] || return 0
	id=${f##*/}
	id=${id%.jsonl}
	users=$(grep -m8 '"type":"user"' "$f") || return 0
	title=$(grep -m1 '"type":"ai-title"' "$f") || true
	# The tail can start mid-line, so jq parses this one leniently (fromjson?).
	renamed=$(tail -c 65536 "$f" | grep '"type":"custom-title"' | tail -1) || true
	cwd=$(printf '%s\n' "$users" | grep -m1 -o '"cwd":"[^"]*"') || true
	cwd=${cwd#\"cwd\":\"}
	cwd=${cwd%\"}
	[ -z "$cwd" ] || [ -d "$cwd" ] || gone=1
	ts=$(mtime "$f")
	printf '%s\n%s\n' "$users" "$title" |
		jq -rs --arg id "$id" --arg f "$f" --arg ts "$ts" --arg age "$(age "$ts")" --arg gone "$gone" --arg renamed "$renamed" '
		"\u001b[2m" as $dim | "\u001b[0m" as $reset
		| [.[] | select(.type == "user")] as $u
		| ($u[0].cwd // "?") as $cwd
		| (($cwd | split("/") | last) // "?") as $proj
		| ([$u[] | .gitBranch? // empty | select(. != "" and . != "HEAD")] | .[0] // "") as $branch
		| ([.[] | select(.type == "ai-title") | .aiTitle? // empty | select(. != "")] | .[0]) as $ai
		| ([$u[] | .message.content? | select(type == "string")
			| select(startswith("<") | not)] | .[0]) as $prompt
		| ([$renamed | fromjson? | .customTitle? // empty | select(. != "")] | .[0]) as $custom
		| ($custom // $ai // $prompt // "(no prompt)" | gsub("\\s+"; " ") | .[0:100]) as $title
		| (($age + "     ")[0:5] + ($proj + "                         ")[0:25] + " " + $title) as $base
		| (if $branch == "" then "" else " [" + $branch + "]" end) as $tag
		| (if $gone == "1" then $dim + $base + $tag + " (folder gone)" + $reset
			else $base + $dim + $tag + $reset end) as $display
		| [$ts, $display, $f, $id, $cwd, $title, $branch] | @tsv'
}

# Keep rows whose cwd (field 4) is DIR or below it; an empty DIR keeps everything.
under() {
	VAULT_UNDER=$1 awk -F'\t' '
		BEGIN { r = ENVIRON["VAULT_UNDER"] }
		r == "" || $4 == r || index($4, r "/") == 1 { print; fflush() }'
}

lower() { tr '[:upper:]' '[:lower:]'; }

# Print FILE as the picker's scan writes it, until FILE.done appears. A line can be
# half-written when we reach the end; it is held back until the rest arrives.
# Also stops when the scan (pid in FILE.pid) is gone or the picker has cleaned up,
# and after 30s with nothing new, so a reload left behind by a closed picker ends.
follow() {
	local line="" buf="" finished idle=0 pid=""
	exec 4< "$1"
	[ ! -f "$1.pid" ] || pid=$(cat "$1.pid")
	while :; do
		finished=0
		if [ -f "$1.done" ] || [ ! -e "$1" ] || { [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; }; then
			finished=1
		fi
		while IFS= read -r line <&4; do
			printf '%s\n' "$buf$line"
			buf="" idle=0
		done
		buf=$buf$line
		[ $finished = 0 ] || break
		idle=$((idle + 1))
		[ $idle -lt 600 ] || break
		sleep 0.05
	done
	exec 4<&-
}

# Args: cache [DIR]. The picker's scan, filtered to DIR; streamed while it still runs.
cached() {
	if [ -f "$1.done" ]; then under "$2" < "$1"
	else follow "$1" | under "$2"
	fi
}

# Session ids whose indexed text contains every word given (already lowercased).
matching() {
	[ -d "$INDEX" ] || return 0
	(
		cd "$INDEX"
		shopt -s nullglob
		hits=(*.lc)
		for w in "$@"; do
			[ ${#hits[@]} -gt 0 ] || exit 0
			# Names are <uuid>.lc, so splitting grep's output on whitespace is safe.
			# shellcheck disable=SC2207
			hits=($(grep -lF -e "$w" -- "${hits[@]}")) || exit 0
		done
		[ ${#hits[@]} -eq 0 ] || printf '%s\n' "${hits[@]%.lc}"
	)
}

# Lines on stdin that contain one of the query's words, cut to a window around the
# first hit, with every hit highlighted.
snippets() {
	VAULT_Q=$1 awk '
		BEGIN {
			n = split(tolower(ENVIRON["VAULT_Q"]), w, /[ \t]+/)
			on = "\033[1;33m"; off = "\033[0m"
		}
		{
			l = tolower($0); p = 0
			for (i = 1; i <= n; i++) if (w[i] != "" && (p = index(l, w[i]))) break
			if (!p) next
			s = p - 60; if (s < 1) s = 1
			seg = substr($0, s, 200); lseg = tolower(seg); out = ""; pos = 1
			while (pos <= length(seg)) {
				best = 0; len = 0
				for (i = 1; i <= n; i++) {
					if (w[i] == "") continue
					q = index(substr(lseg, pos), w[i])
					if (q && (!best || q < best)) { best = q; len = length(w[i]) }
				}
				if (!best) { out = out substr(seg, pos); break }
				out = out substr(seg, pos, best - 1) on substr(seg, pos + best - 1, len) off
				pos += best - 1 + len
			}
			print (s > 1 ? "…" : "") out (s + 200 <= length($0) ? "…" : "")
			if (++c >= 20) exit
		}'
}

# The project the user was looking at when vault opened: the focused pane's directory,
# widened to its git root so sessions started in subdirectories count too.
here_root() {
	local dir
	dir=$(herdr pane list 2>/dev/null | jq -r --arg self "${HERDR_PANE_ID:-}" '
		[.result.panes[]? | select(.focused and .pane_id != $self)][0]
		| .foreground_cwd // .cwd // empty' 2>/dev/null) || true
	# A popup is not a pane (herdr gives it no HERDR_PANE_ID and leaves it out of
	# pane list), so the focused pane here is the one vault was opened from, even when
	# that pane sits in the plugin's own folder.
	[ -n "$dir" ] && [ -d "$dir" ] || return 0
	git -C "$dir" rev-parse --show-toplevel 2>/dev/null || printf '%s\n' "$dir"
}

# Handoff between the picker and the launch action. herdr injects the state dir into
# both, so this only falls back when the script is run outside herdr.
# ponytail: one fixed path, read ~30ms after it is written. Two picks would have to land
# inside that window to collide; make it per-invocation if that ever happens.
pending_file() {
	local dir=${HERDR_PLUGIN_STATE_DIR:-${TMPDIR:-/tmp}}
	mkdir -p "$dir"
	printf '%s/pending' "$dir"
}

case "${1:-}" in
	# One row for one transcript. Exists so --list can fan out over xargs.
	--row)
		row "$2"
		exit 0
		;;
	# One chunk of transcripts, fanned out and re-ordered within the chunk.
	--chunk)
		shift
		printf '%s\0' "$@" | xargs -0 -P 8 -n 1 "$SELF" --row | sort -rn -k1,1 | cut -f2-
		exit 0
		;;
	# List mode: also the seam the self-check runs against. `--list DIR` keeps only
	# sessions started in DIR or below it.
	# Scanning is process-bound, not IO-bound, so it fans out 8 ways. A global sort would
	# hold every row back until the last one landed, so instead the files go through in
	# mtime order in chunks: each chunk streams out as it finishes, newest first.
	--list)
		shopt -s nullglob
		files=("$ROOT"/*/*.jsonl)
		[ ${#files[@]} -gt 0 ] || exit 0
		mtimes "${files[@]}" |
			sort -rn | cut -d' ' -f2- | tr '\n' '\0' |
			xargs -0 -n 16 "$SELF" --chunk | under "${2:-}"
		exit 0
		;;
	# Args: cache [DIR]. The rows the picker scanned, filtered to DIR.
	--cached)
		cached "$2" "${3:-}"
		exit 0
		;;
	# Bring the text index up to date: (re)extract transcripts newer than their text,
	# drop text whose transcript is gone. Only changed sessions cost anything after the
	# first run, which takes a couple of seconds for ~500 transcripts.
	--index)
		shopt -s nullglob
		mkdir -p "$INDEX"
		files=("$ROOT"/*/*.jsonl)
		live=""
		if [ ${#files[@]} -gt 0 ]; then
			printf '%s\0' "${files[@]}" | xargs -0 -P 8 -n 16 "$SELF" --index-files
			live=$(printf '%s\n' "${files[@]##*/}")
		fi
		for t in "$INDEX"/*.txt "$INDEX"/*.lc; do
			id=${t##*/}
			case $'\n'"$live"$'\n' in
				*$'\n'"${id%.*}.jsonl"$'\n'*) ;;
				*) rm -f "$t" ;;
			esac
		done
		# Leftovers from an extraction that was killed halfway.
		find "$INDEX" -name '*.tmp.*' -mmin +10 -exec rm -f {} + 2>/dev/null || true
		exit 0
		;;
	--index-files)
		shift
		for f; do
			id=${f##*/}
			t="$INDEX/${id%.jsonl}.txt"
			[ "$f" -nt "$t" ] || [ ! -f "${t%.txt}.lc" ] || continue
			# grep first: jq only sees message records, which keeps a full build ~20x faster.
			{ grep -E '"type":"(user|assistant)"' "$f" || true; } |
				jq -rR "$INDEX_JQ" > "$t.tmp.$$" 2>/dev/null || true
			lower < "$t.tmp.$$" > "$t.lc.tmp.$$" || true
			# .txt last: its mtime is what says this transcript is up to date.
			mv -f "$t.lc.tmp.$$" "${t%.txt}.lc"
			mv -f "$t.tmp.$$" "$t"
		done
		exit 0
		;;
	# Args: run here|all. The project toggles; the picker reads the choice back on reload.
	--scope)
		if [ "$3" = here ]; then cp "$2/here" "$2/dir"; else : > "$2/dir"; fi
		exit 0
		;;
	# Args: run title|text. Which of the two searches the picker is in.
	--mode)
		printf '%s' "$3" > "$2/mode"
		exit 0
		;;
	# Args: run. The prompt for the current project and mode.
	--prompt)
		dir=$(cat "$2/dir" 2>/dev/null) || dir=""
		name=${dir##*/}
		[ "$(cat "$2/mode" 2>/dev/null)" = text ] && name="${name:-vault} text"
		printf '%s> ' "${name:-vault}"
		exit 0
		;;
	# Args: run [query]. The picker's rows for the current project and mode. In text mode
	# only sessions whose messages contain every word of the query, still newest first.
	--refresh)
		run=$2
		dir=$(cat "$run/dir" 2>/dev/null) || dir=""
		read -r -a words <<< "$(printf '%s' "${3:-}" | lower)"
		if [ "$(cat "$run/mode" 2>/dev/null)" != text ] || [ ${#words[@]} -eq 0 ]; then
			cached "$run/rows" "$dir"
			exit 0
		fi
		# Index once per picker, on the first text search, so title search never pays.
		[ -f "$run/indexed" ] || { "$SELF" --index; : > "$run/indexed"; }
		ids=$(matching "${words[@]}")
		cached "$run/rows" "$dir" | VAULT_IDS=$ids awk -F'\t' '
			BEGIN { n = split(ENVIRON["VAULT_IDS"], a, "\n"); for (i = 1; i <= n; i++) ok[a[i]] }
			$3 in ok { print; fflush() }'
		exit 0
		;;
	# Args: path id cwd title branch (hidden fields 2-6 of the row), then in text mode
	# the query, whose hits are shown first.
	--preview)
		path=$2 id=$3 cwd=$4 title=${5:-} branch=${6:-} query=${7:-}
		printf '\033[1m%s\033[0m\n%s' "$title" "$cwd"
		[ -z "$branch" ] || printf '  [%s]' "$branch"
		[ -d "$cwd" ] || printf '  \033[31m(folder gone)\033[0m'
		printf '\n\033[2m%s\033[0m\n\n' "$id"
		if [ -n "${query// /}" ] && [ -f "$INDEX/$id.txt" ]; then
			printf '\033[1mMatches\033[0m\n'
			snippets "$query" < "$INDEX/$id.txt"
			printf '\n\033[1mConversation\033[0m\n'
		fi
		jq -r 'select(.type == "user" or .type == "assistant")
			| (.message.content // "") as $c
			| (if ($c | type) == "string" then $c
				else ([$c[]? | select(.type == "text") | .text] | join(" ")) end) as $t
			| select($t != "")
			| "\(.type | ascii_upcase): \($t[0:400])\n"' "$path" 2>/dev/null | tail -60
		exit 0
		;;
	# Args: id cwd [--fork]. Forking starts a new session from the old one's history.
	--resume)
		id=$2 cwd=$3 mode=resume
		[ "${4:-}" = --fork ] && mode=fork
		if [ ! -d "$cwd" ]; then
			echo "This session's folder no longer exists: $cwd"
			echo "Press Enter to close."
			read -r _
			exit 1
		fi

		# Already running: focus it. Resuming a live session twice corrupts the transcript.
		# A fork writes to a new transcript, so it can run alongside the original.
		if [ "$mode" = resume ]; then
			pane=$(herdr agent list 2>/dev/null |
				jq -r --arg id "$id" '.result.agents[]? | select(.agent_session.value == $id) | .pane_id' |
				head -1)
			if [ -n "$pane" ]; then
				herdr agent focus "$pane" >/dev/null
				exit 0
			fi
		fi

		label=${cwd##*/}
		pane=$(herdr tab create --cwd "$cwd" --label "$label" --focus |
			jq -r '.result.root_pane.pane_id')

		# Hand the launch to a plugin action and exit. The action runs under the herdr
		# server, so it outlives this popup; anything backgrounded here dies with the pane.
		printf '%s\t%s\t%s\t%s\n' "$pane" "$id" "$mode" "$label" > "$(pending_file)"
		herdr plugin action invoke launch --plugin vault >/dev/null
		exit 0
		;;
	--launch)
		pending=$(pending_file)
		[ -f "$pending" ] || exit 0
		IFS=$'\t' read -r pane id mode label < "$pending"
		rm -f "$pending"
		args=(--resume "$id")
		[ "$mode" = fork ] && args+=(--fork-session)

		# Wait for the prompt, then clear the line: agent start appends to whatever is
		# already on it, and a keystroke can land here between tab create and launch.
		herdr pane wait-output "$pane" --regex '\S' --timeout 10000 >/dev/null 2>&1 || true
		sleep 0.5
		herdr pane send-keys "$pane" ctrl+u >/dev/null 2>&1 || true

		herdr agent start "$label" --kind claude --pane "$pane" -- "${args[@]}" >/dev/null ||
			# Leave the command on the prompt so the resume is one keypress away.
			herdr pane send-text "$pane" "claude ${args[*]}" >/dev/null
		exit 0
		;;
esac

for bin in fzf jq herdr; do
	command -v "$bin" >/dev/null || { echo "vault needs $bin on PATH"; read -r _; exit 1; }
done

# fzf hands these strings to a shell, so quote the paths in case they contain spaces.
# Placeholders like {3} are quoted by fzf itself.
self_q=$(printf '%q' "$SELF")

# This picker's state: rows (the one scan of every transcript, which reloads filter
# instead of scanning again), dir (the project filter), mode (title or text search),
# here. The scan writes to a file rather than straight into fzf: fzf stops reading its
# input at the first reload, and a scan piped into it would stall right there.
run=$(mktemp -d "${TMPDIR:-/tmp}/herdr-vault.XXXXXX")
: > "$run/rows"
{ "$SELF" --list > "$run/rows"; : > "$run/rows.done"; } &
scan=$!
printf '%s' "$scan" > "$run/rows.pid"
trap 'kill "$scan" 2>/dev/null || true; rm -rf "$run"' EXIT
run_q=$(printf '%q' "$run")
refresh="$self_q --refresh $run_q {q}"
prompt="transform-prompt($self_q --prompt $run_q)"
preview="$self_q --preview {2} {3} {4} {5} {6}"

# Two searches. Titles: fzf's own fuzzy match on the row. Message text: fzf stops
# matching and every keystroke reloads the rows from the text index instead. fzf 0.38
# cannot make one key toggle both ways (that needs transform, 0.45), so it is two keys,
# each unbinding itself and rebinding the other.
header='enter: resume   ctrl-f: fork   esc: cancel'$'\n''ctrl-t: search message text   ctrl-r: search titles'
binds=(
	--bind="enter:become($self_q --resume {3} {4})"
	--bind="ctrl-f:become($self_q --resume {3} {4} --fork)"
	--bind="start:unbind(change,ctrl-r)"
	--bind="change:reload:$refresh"
	--bind="ctrl-t:unbind(ctrl-t)+rebind(change,ctrl-r)+execute-silent($self_q --mode $run_q text)+$prompt+disable-search+change-preview($preview {q})+reload:$refresh"
	--bind="ctrl-r:unbind(change,ctrl-r)+rebind(ctrl-t)+execute-silent($self_q --mode $run_q title)+$prompt+enable-search+change-preview($preview)+reload:$refresh"
)

here=$(here_root)
if [ -n "$here" ]; then
	# The path goes through a file, not the bind string, so no character in it can
	# end an action early.
	printf '%s' "$here" > "$run/here"
	binds+=(
		--bind="ctrl-p:execute-silent($self_q --scope $run_q here)+$prompt+reload:$refresh"
		--bind="ctrl-a:execute-silent($self_q --scope $run_q all)+$prompt+reload:$refresh"
	)
	header="$header"$'\n'"ctrl-p: only ${here##*/}   ctrl-a: all projects"
fi

follow "$run/rows" | fzf --ansi --delimiter='\t' --with-nth=1 \
	--preview="$preview" --preview-window='right:55%:wrap' \
	"${binds[@]}" \
	--header="$header" \
	--prompt='vault> '
