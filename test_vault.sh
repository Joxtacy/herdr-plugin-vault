#!/usr/bin/env bash
# Self-check for vault.sh. Run: ./test_vault.sh
# Covers row parsing, ordering, the project filter, the message-text index and search,
# resume/fork handoff, and picker startup, with fzf and herdr stubbed.
set -euo pipefail
cd "$(dirname "$0")"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# The text index lives under the cache dir: keep it in here, away from the real one.
export XDG_CACHE_HOME="$tmp/xdg"
fail() { echo "FAIL: $*"; exit 1; }
field() { printf '%s\n' "$1" | cut -f"$2"; }
strip() { sed $'s/\033\\[[0-9;]*m//g'; }

projects="$tmp/projects"
work="$tmp/work"
mkdir -p "$projects/a" "$projects/b" "$projects/c" "$work/demo/sub" "$work/other"
new="$projects/a/11111111-2222-3333-4444-555555555555.jsonl"
sub="$projects/b/22222222-2222-3333-4444-555555555555.jsonl"
old="$projects/c/66666666-7777-8888-9999-000000000000.jsonl"

# Newest: has Claude's own title, a branch, and noise records before the real prompt.
cat > "$new" <<EOF
{"type":"file-history-snapshot","messageId":"x"}
{"type":"user","cwd":"$work/demo","gitBranch":"feat/login","message":{"content":"<command-name>/init</command-name>"}}
{"type":"user","cwd":"$work/demo","gitBranch":"feat/login","message":{"content":[{"type":"tool_result","content":"noise"}]}}
{"type":"user","cwd":"$work/demo","gitBranch":"feat/login","message":{"content":"real   first\nprompt"}}
{"type":"ai-title","aiTitle":"Login form   validation","sessionId":"x"}
{"type":"assistant","message":{"content":[{"type":"text","text":"The Kumquat parser needs papaya"},{"type":"tool_use","name":"Bash","input":{"command":"zucchini --run"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","content":"zucchini output"}]}}
EOF
# Middle: a subdirectory of demo, no title record, detached HEAD.
cat > "$sub" <<EOF
{"type":"user","cwd":"$work/demo/sub","gitBranch":"HEAD","message":{"content":"sub prompt"}}
{"type":"assistant","message":{"content":"papaya only here"}}
EOF
# Renamed twice, late in a long session: the latest rename wins over Claude's title,
# even when it sits far from the start of the file.
renamed="$projects/a/33333333-2222-3333-4444-555555555555.jsonl"
{
	echo '{"type":"user","cwd":"'"$work/demo"'","message":{"content":"renamed prompt"}}'
	echo '{"type":"ai-title","aiTitle":"Auto title"}'
	echo '{"type":"custom-title","customTitle":"first name"}'
	for _ in $(seq 400); do echo '{"type":"assistant","message":{"content":"padding padding padding padding padding padding padding padding"}}'; done
	echo '{"type":"custom-title","customTitle":"final name"}'
} > "$renamed"
touch -t 202401010000 "$renamed"

# Oldest: its folder is gone.
cat > "$old" <<EOF
{"type":"user","cwd":"$work/deleted","message":{"content":"older prompt"}}
EOF
touch -t 202501010000 "$sub"
touch -t 202001010000 "$old"

# --list: rows newest first, nothing on stderr.
out=$(CLAUDE_PROJECTS_DIR="$projects" ./vault.sh --list 2>"$tmp/err")
[ ! -s "$tmp/err" ] || fail "--list wrote to stderr: $(cat "$tmp/err")"
[ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" -eq 4 ] || fail "expected 4 rows, got: $out"

r=$(printf '%s\n' "$out" | sed -n 1p)
[ "$(field "$r" 2)" = "$new" ] || fail "path=$(field "$r" 2)"
[ "$(field "$r" 3)" = "11111111-2222-3333-4444-555555555555" ] || fail "newest row first, got id=$(field "$r" 3)"
[ "$(field "$r" 4)" = "$work/demo" ] || fail "cwd=$(field "$r" 4)"
[ "$(field "$r" 5)" = "Login form validation" ] || fail "ai-title not used: $(field "$r" 5)"
[ "$(field "$r" 6)" = "feat/login" ] || fail "branch=$(field "$r" 6)"
display=$(field "$r" 1 | strip)
[ "$display" = "0m   demo                      Login form validation [feat/login]" ] ||
	fail "bad display: $display"

r=$(printf '%s\n' "$out" | sed -n 2p)
[ "$(field "$r" 5)" = "sub prompt" ] || fail "first prompt is the fallback title, got: $(field "$r" 5)"
[ -z "$(field "$r" 6)" ] || fail "HEAD should not show as a branch: $(field "$r" 6)"
[[ "$(field "$r" 1 | strip)" =~ ^[0-9]+d\ *sub\ +sub\ prompt$ ]] || fail "bad display: $(field "$r" 1 | strip)"

r=$(printf '%s\n' "$out" | sed -n 3p)
[ "$(field "$r" 5)" = "final name" ] || fail "latest rename not used as title: $(field "$r" 5)"

r=$(printf '%s\n' "$out" | sed -n 4p)
[ "$(field "$r" 3)" = "66666666-7777-8888-9999-000000000000" ] || fail "oldest row last, got id=$(field "$r" 3)"
[[ "$(field "$r" 1 | strip)" == *"older prompt (folder gone)" ]] || fail "gone folder not marked: $(field "$r" 1 | strip)"
case "$(field "$r" 1)" in $'\033[2m'*) ;; *) fail "gone row not dimmed" ;; esac

# --list DIR: only sessions in DIR or below. demo2 must not match demo by prefix.
mkdir -p "$work/demo2"
filtered=$(CLAUDE_PROJECTS_DIR="$projects" ./vault.sh --list "$work/demo" | cut -f3 | tr '\n' ' ')
[ "$filtered" = "11111111-2222-3333-4444-555555555555 22222222-2222-3333-4444-555555555555 33333333-2222-3333-4444-555555555555 " ] ||
	fail "--list DIR kept the wrong rows: $filtered"
[ -z "$(CLAUDE_PROJECTS_DIR="$projects" ./vault.sh --list "$work/demo2")" ] || fail "--list matched a sibling by prefix"

# --cached: filters the picker's saved rows without rescanning. While the scan is still
# writing them it streams them as they come, holding back a half-written line.
CLAUDE_PROJECTS_DIR="$projects" ./vault.sh --list > "$tmp/all"
mkdir -p "$tmp/empty"
head -c 300 "$tmp/all" > "$tmp/cache"
{ sleep 0.3; tail -c +301 "$tmp/all" >> "$tmp/cache"; : > "$tmp/cache.done"; } &
streamed=$(CLAUDE_PROJECTS_DIR="$tmp/empty" ./vault.sh --cached "$tmp/cache" "$work/demo" | cut -f3 | tr '\n' ' ')
wait
[ "$streamed" = "$(CLAUDE_PROJECTS_DIR="$projects" ./vault.sh --list "$work/demo" | cut -f3 | tr '\n' ' ')" ] ||
	fail "--cached on a scan in progress: $streamed"
# A scan that died without finishing: what it wrote comes out, and --cached does not
# sit waiting for a .done that will never appear.
rm -f "$tmp/cache.done"
sleep 0 &
dead=$!
wait "$dead"
printf '%s' "$dead" > "$tmp/cache.pid"
start=$(date +%s)
[ "$(CLAUDE_PROJECTS_DIR="$tmp/empty" ./vault.sh --cached "$tmp/cache" | wc -l | tr -d ' ')" -eq 4 ] ||
	fail "--cached lost rows of a dead scan"
[ $(($(date +%s) - start)) -lt 5 ] || fail "--cached kept waiting on a dead scan"
rm -f "$tmp/cache.pid"
: > "$tmp/cache.done"
[ "$(CLAUDE_PROJECTS_DIR="$tmp/empty" ./vault.sh --cached "$tmp/cache" "$work/demo" | wc -l | tr -d ' ')" -eq 3 ] ||
	fail "--cached DIR did not filter the saved rows"
[ "$(CLAUDE_PROJECTS_DIR="$tmp/empty" ./vault.sh --cached "$tmp/cache" | wc -l | tr -d ' ')" -eq 4 ] ||
	fail "--cached without DIR did not return every saved row"

# --list on an empty projects dir: no rows, clean exit.
out=$(CLAUDE_PROJECTS_DIR="$tmp/empty" ./vault.sh --list 2>"$tmp/err") || fail "--list on empty dir exited non-zero"
[ -z "$out" ] || fail "--list on empty dir printed: $out"
[ ! -s "$tmp/err" ] || fail "--list on empty dir wrote to stderr: $(cat "$tmp/err")"

# --index: one text file per transcript with only the messages, plus a lowercased copy
# for searching. Tool calls, tool output and injected wrappers stay out.
nid=11111111-2222-3333-4444-555555555555
sid=22222222-2222-3333-4444-555555555555
index="$XDG_CACHE_HOME/herdr-vault/text"
CLAUDE_PROJECTS_DIR="$projects" ./vault.sh --index 2>"$tmp/err" || fail "--index exited non-zero"
[ ! -s "$tmp/err" ] || fail "--index wrote to stderr: $(cat "$tmp/err")"
grep -q 'The Kumquat parser needs papaya' "$index/$nid.txt" || fail "assistant text not indexed: $(cat "$index/$nid.txt")"
grep -q 'real   first' "$index/$nid.txt" || fail "user prompt not indexed"
grep -q 'the kumquat parser' "$index/$nid.lc" || fail "search copy not lowercased: $(cat "$index/$nid.lc")"
! grep -q zucchini "$index/$nid.txt" || fail "tool call or output indexed"
! grep -q 'command-name' "$index/$nid.txt" || fail "injected wrapper indexed"

# --index again: unchanged transcripts are skipped, changed ones re-extracted, and
# text whose transcript is gone is dropped.
echo 'kept' >> "$index/$nid.txt"
echo '{"type":"assistant","message":{"content":"Durian season"}}' >> "$sub"
touch -t 202501010000 "$sub"
touch -t 202001010000 "$index/$sid.txt"
: > "$index/99999999-0000-0000-0000-000000000000.txt"
: > "$index/99999999-0000-0000-0000-000000000000.lc"
CLAUDE_PROJECTS_DIR="$projects" ./vault.sh --index
grep -q '^kept$' "$index/$nid.txt" || fail "unchanged transcript was re-extracted"
grep -q 'durian season' "$index/$sid.lc" || fail "changed transcript not re-extracted"
if [ -e "$index/99999999-0000-0000-0000-000000000000.txt" ] || [ -e "$index/99999999-0000-0000-0000-000000000000.lc" ]; then
	fail "text of a deleted transcript was kept"
fi

# --refresh in text mode: sessions containing every word, case ignored, newest first,
# within the project filter. In title mode it returns every row and fzf filters.
run="$tmp/run"
mkdir -p "$run"
CLAUDE_PROJECTS_DIR="$projects" ./vault.sh --list > "$run/rows"
: > "$run/rows.done"
: > "$run/indexed"
search() { CLAUDE_PROJECTS_DIR="$projects" ./vault.sh --refresh "$run" "$1" | cut -f3 | tr '\n' ' '; }
./vault.sh --mode "$run" text
[ "$(./vault.sh --prompt "$run")" = "vault text> " ] || fail "text prompt: $(./vault.sh --prompt "$run")"
[ "$(search 'PAPAYA')" = "$nid $sid " ] || fail "single word: $(search PAPAYA)"
[ "$(search 'papaya  kumquat')" = "$nid " ] || fail "every word must match: $(search 'papaya kumquat')"
[ -z "$(search 'zucchini')" ] || fail "tool output is searchable"
[ -z "$(search 'nosuchword')" ] || fail "no match should give no rows"
[ "$(search '' | wc -w | tr -d ' ')" -eq 4 ] || fail "empty query should give every row"
printf '%s' "$work/demo/sub" > "$run/here"
./vault.sh --scope "$run" here
[ "$(search 'papaya')" = "$sid " ] || fail "project filter ignored in text mode: $(search papaya)"
[ "$(./vault.sh --prompt "$run")" = "sub text> " ] || fail "project text prompt: $(./vault.sh --prompt "$run")"
./vault.sh --scope "$run" all
./vault.sh --mode "$run" title
[ "$(./vault.sh --prompt "$run")" = "vault> " ] || fail "title prompt: $(./vault.sh --prompt "$run")"
[ "$(search 'papaya' | wc -w | tr -d ' ')" -eq 4 ] || fail "title mode should leave filtering to fzf"

# The first text search builds the index if this picker has not yet.
rm -rf "$index" "$run/indexed"
./vault.sh --mode "$run" text
[ "$(search 'durian')" = "$sid " ] || fail "first text search did not build the index"
[ -f "$run/indexed" ] || fail "index built but not marked for this picker"

# --preview with a query: the hits come first, highlighted.
./vault.sh --preview "$new" "$nid" "$work/demo" "Login" "" "kumquat" > "$tmp/preview"
grep -q 'Matches' "$tmp/preview" || fail "preview shows no matches: $(cat "$tmp/preview")"
grep -q $'\033\[1;33mKumquat\033\[0m parser' "$tmp/preview" || fail "hit not highlighted: $(cat "$tmp/preview")"
./vault.sh --preview "$new" "$nid" "$work/demo" "Login" "" > "$tmp/preview"
! grep -q 'Matches' "$tmp/preview" || fail "preview shows matches without a query"

# Stubs. herdr logs its calls and answers the few queries vault makes. The fzf stub
# records its args and the rows it got, then runs the preview for row 1 the way fzf
# would: hidden fields substituted for {2}..{6}, each one shell-quoted.
mkdir -p "$tmp/bin" "$tmp/state"
cat > "$tmp/bin/herdr" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_OUT/herdr.log"
case "$1 $2" in
	"pane list") printf '{"result":{"panes":[{"pane_id":"w1:p1","focused":true,"cwd":"%s"}]}}\n' "${STUB_FOCUSED:-}" ;;
	"agent list") printf '{"result":{"agents":[{"pane_id":"w1:p5","agent_session":{"value":"%s"}}]}}\n' "${STUB_RUNNING:-}" ;;
	"tab create") echo '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
esac
EOF
cat > "$tmp/bin/fzf" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$STUB_OUT/fzf.args"
cat > "$STUB_OUT/rows"
rm -f "$STUB_OUT/here"
for d in "$TMPDIR"/herdr-vault.*; do [ ! -f "$d/here" ] || cp "$d/here" "$STUB_OUT/here"; done
IFS=$'\t' read -r -a f < "$STUB_OUT/rows"
for arg; do
	case "$arg" in --preview=*)
		cmd=${arg#--preview=}
		for i in 2 3 4 5 6; do cmd=${cmd//\{$i\}/$(printf '%q' "${f[$((i - 1))]}")}; done
		bash -c "$cmd" > "$STUB_OUT/preview" ;;
	esac
done
EOF
chmod +x "$tmp/bin/herdr" "$tmp/bin/fzf"
mkdir -p "$tmp/tmpdir"
export STUB_OUT=$tmp HERDR_PLUGIN_STATE_DIR="$tmp/state" TMPDIR="$tmp/tmpdir"
stubbed() { PATH="$tmp/bin:$PATH" CLAUDE_PROJECTS_DIR="$projects" "$@"; }

# Picker startup, opened from a pane in demo/sub: the project filter targets demo/sub.
STUB_FOCUSED="$work/demo/sub" stubbed ./vault.sh </dev/null >/dev/null 2>"$tmp/err" ||
	fail "picker exited non-zero: $(cat "$tmp/err")"
[ ! -s "$tmp/err" ] || fail "picker wrote to stderr: $(cat "$tmp/err")"
[ "$(wc -l < "$tmp/rows" | tr -d ' ')" -eq 4 ] || fail "fzf got $(wc -l < "$tmp/rows") rows, expected 4"
grep -q 'Login form validation' "$tmp/preview" || fail "preview header missing title: $(cat "$tmp/preview")"
grep -q 'USER: real   first' "$tmp/preview" || fail "preview missing conversation: $(cat "$tmp/preview")"
grep -q -- '^--bind=ctrl-p:execute-silent(.* --scope .* here)' "$tmp/fzf.args" || fail "ctrl-p not bound: $(cat "$tmp/fzf.args")"
[ "$(cat "$tmp/here")" = "$work/demo/sub" ] || fail "ctrl-p not aimed at the focused pane's dir: $(cat "$tmp/here" 2>/dev/null)"
grep -q -- '^--bind=start:unbind(change,ctrl-r)$' "$tmp/fzf.args" || fail "picker does not start in title search"
grep -q -- '^--bind=ctrl-t:.*disable-search.*reload:.* --refresh .* {q}$' "$tmp/fzf.args" || fail "ctrl-t not bound to text search: $(cat "$tmp/fzf.args")"
[ -z "$(ls "$tmp/tmpdir")" ] || fail "picker left its state behind: $(ls "$tmp/tmpdir")"

# Opened from a pane inside the plugin's own folder (where a linked dev copy lives):
# that pane is still the project ctrl-p narrows to.
STUB_FOCUSED="$PWD" stubbed ./vault.sh </dev/null >/dev/null 2>&1 || fail "picker failed from the plugin's folder"
[ "$(cat "$tmp/here" 2>/dev/null)" = "$(git rev-parse --show-toplevel 2>/dev/null || pwd)" ] ||
	fail "ctrl-p dropped when opened from the plugin's folder: $(cat "$tmp/here" 2>/dev/null)"

# With no focused pane, the project keys are left out rather than bound to nothing.
STUB_FOCUSED="" stubbed ./vault.sh </dev/null >/dev/null 2>&1 || fail "picker failed with no focused pane"
! grep -q 'ctrl-p' "$tmp/fzf.args" || fail "ctrl-p bound with no focused pane"
[ ! -f "$tmp/here" ] || fail "project dir saved with no focused pane"

# Resume: a session already running is focused, not started again.
: > "$tmp/herdr.log"
STUB_RUNNING=11111111-2222-3333-4444-555555555555 stubbed ./vault.sh --resume 11111111-2222-3333-4444-555555555555 "$work/demo" >/dev/null
grep -q '^agent focus w1:p5$' "$tmp/herdr.log" || fail "running session not focused: $(cat "$tmp/herdr.log")"
! grep -q '^tab create' "$tmp/herdr.log" || fail "running session was started twice"

# Fork: always a new tab, even while the original runs, and claude gets --fork-session.
: > "$tmp/herdr.log"
STUB_RUNNING=11111111-2222-3333-4444-555555555555 stubbed ./vault.sh --resume 11111111-2222-3333-4444-555555555555 "$work/demo" --fork >/dev/null
grep -q '^tab create' "$tmp/herdr.log" || fail "fork did not open a tab: $(cat "$tmp/herdr.log")"
stubbed ./vault.sh --launch
grep -q -- '^agent start demo --kind claude --pane w1:p9 -- --resume 11111111-2222-3333-4444-555555555555 --fork-session$' "$tmp/herdr.log" ||
	fail "fork launch wrong: $(cat "$tmp/herdr.log")"

# Plain resume launches without --fork-session.
: > "$tmp/herdr.log"
stubbed ./vault.sh --resume 22222222-2222-3333-4444-555555555555 "$work/demo/sub" >/dev/null
stubbed ./vault.sh --launch
grep -q -- '^agent start sub --kind claude --pane w1:p9 -- --resume 22222222-2222-3333-4444-555555555555$' "$tmp/herdr.log" ||
	fail "resume launch wrong: $(cat "$tmp/herdr.log")"

echo "ok"
