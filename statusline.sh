#!/bin/bash
# Claude Code status line — model · context % · cost · cache breakdown · per-model totals (incl. sub-agents)
# Dependencies: bash 3.2+, awk, sed, grep (POSIX standard — no jq or python required)
#
# Two modes. Hook mode (no arguments): Claude Code pipes the session JSON on stdin.
# Transcript mode (any flag): renders the same line from the files Claude Code already writes
# (~/.claude/sessions/<pid>.json + the session transcript), for a tmux status bar. That is the
# compliant route where managed settings set allowManagedHooksOnly, which drops the user-level
# statusLine; this mode reads files only and never touches Claude Code settings or hooks.
export LC_ALL=C   # force period as decimal separator regardless of system locale

_usage() {
  cat <<'EOF'
usage: statusline.sh                        hook mode: session JSON on stdin (statusLine)
       statusline.sh --pane <pid> [opts]    transcript mode: the Claude Code session running
                                            under a tmux pane (#{pane_pid})
       statusline.sh --session <id> [opts]  transcript mode: a session id
       statusline.sh --transcript <path> [opts]
options:
  --tmux        emit tmux #[...] styles instead of ANSI escapes
  --line N      print the tmux status row N (0-4): the turn line when N is the turn row,
                else per-model Σ row N - turn row; row 4, the last one tmux allows, also
                takes every further Σ row joined with " │ ". The Σ /compact row needs the
                hook's cost and is never shown in transcript mode.
  --turn-row T  the row holding the turn line: 1 (default; row 0 keeps tmux's window list,
                3 Σ rows fit) or 0 (no window list, 4 Σ rows fit). --line 0 implies 0.
  --socket P    on the turn row's render: resize the tmux server at socket P
                (#{socket_path}) to fit the Σ rows, only when that count changes
  --help        this text
Transcript mode prints nothing when no session is found. env: CLAUDE_STATUSLINE_CTX_SIZE
(context window for ids without [1m]; default: 1M for 5.x+ models, 200k for older),
CLAUDE_STATUSLINE_DEBUG=1 (resolution errors on stderr).
EOF
}
_dbg() { [ "${CLAUDE_STATUSLINE_DEBUG:-}" = 1 ] && echo "statusline: $*" >&2; return 0; }

# Colors
RESET=$'\033[0m'
BOLD=$'\033[1m'
DIM=$'\033[2m'
WHITE=$'\033[97m'
CYAN=$'\033[36m'
GREEN=$'\033[32m'
YELLOW=$'\033[33m'
RED=$'\033[91m'
BLUE=$'\033[34m'

mode=stdin; opt_pane=""; opt_session=""; opt_transcript=""; opt_tmux=0; opt_line=""; opt_socket=""; opt_turn=""
# Any flag selects transcript mode, and stdin is never read there: tmux #() gives the command
# no input, so a cat would only block or read garbage.
if [ $# -gt 0 ]; then
  mode=transcript
  while [ $# -gt 0 ]; do
    case "$1" in
      --help|-h) _usage; exit 0 ;;
      --tmux)    opt_tmux=1; shift; continue ;;
      --pane|--session|--transcript|--line|--socket|--turn-row)
        [ $# -ge 2 ] || { _usage >&2; exit 2; }   # bash 3.2 shift 2 with one arg left is a no-op
        case "$1" in
          --pane)       opt_pane="$2" ;;
          --session)    opt_session="$2" ;;
          --transcript) opt_transcript="$2" ;;
          --line)       opt_line="$2" ;;
          --socket)     opt_socket="$2" ;;
          --turn-row)   opt_turn="$2" ;;
        esac
        shift 2 ;;
      *) _usage >&2; exit 2 ;;
    esac
  done
  case "$opt_pane" in *[!0-9]*) _usage >&2; exit 2 ;; esac
  case "$opt_line" in ''|0|1|2|3|4) ;; *) _usage >&2; exit 2 ;; esac
  [ -z "$opt_turn" ] && { [ "$opt_line" = 0 ] && opt_turn=0 || opt_turn=1; }
  case "$opt_turn" in 0|1) ;; *) _usage >&2; exit 2 ;; esac
  # A row above the turn line is tmux's window list, not ours.
  [ -n "$opt_line" ] && [ "$opt_line" -lt "$opt_turn" ] && { _usage >&2; exit 2; }
  [ -n "$opt_pane$opt_session$opt_transcript" ] || { _usage >&2; exit 2; }
else
  # Builtin read, no fork. $(cat) semantics: trailing newlines stripped. read -d '' stops
  # at a NUL (JSON never carries one; $(cat) dropped NULs), and the cat is kept for the rest.
  input=""
  if IFS= read -r -d '' input; then input="$input$(cat)"; fi
  while :; do case "$input" in *$'\n') input=${input%$'\n'} ;; *) break ;; esac; done
fi

# Epoch seconds without a fork where bash allows it: EPOCHSECONDS (5.0+), printf %(%s)T (4.2+),
# date(1) on bash 3.2. One clock read per render, shared by every branch below.
if [ -n "${CLAUDE_STATUSLINE_NOW:-}" ]; then now=$CLAUDE_STATUSLINE_NOW   # env: tests only
elif [ -n "${EPOCHSECONDS:-}" ]; then now=$EPOCHSECONDS
elif [ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" = 4 ] && [ "${BASH_VERSINFO[1]}" -ge 2 ]; }; then
  printf -v now '%(%s)T' -1
else now=$(date +%s); fi

# TTL countdown text and colour for <elapsed seconds> on the 1h tier ($2 = 1) or the 5m tier.
# Shared by the full render and the tick-cache hit below, so both print the same bytes.
_ttl_fmt() {
  local r
  _ttl_color=$GREEN
  if [ "$2" = 1 ]; then
    r=$((3600 - $1))
    if [ "$r" -le 0 ]; then _ttl_timer="expired"; _ttl_color=$RED
    else
      printf -v _ttl_timer '%d:%02d:%02d' $((r / 3600)) $(((r % 3600) / 60)) $((r % 60))
      if [ "$r" -lt 600 ]; then _ttl_color=$RED
      elif [ "$r" -lt 1200 ]; then _ttl_color=$YELLOW; fi
    fi
  else
    r=$((300 - $1))
    if [ "$r" -le 0 ]; then _ttl_timer="expired"; _ttl_color=$RED
    else
      printf -v _ttl_timer '%d:%02d' $((r / 60)) $((r % 60))
      if [ "$r" -lt 60 ]; then _ttl_color=$RED
      elif [ "$r" -lt 120 ]; then _ttl_color=$YELLOW; fi
    fi
  fi
}

# ── Tick cache (hook mode) ──────────────────────────────────────────────────────────────
# An idle session re-renders every refreshInterval with the same input, and the full render
# costs ~60 forks. The full render stores its output in <state dir>/tick.cache with the
# countdown cut out; a later render with the same stdin and unchanged inputs prints that
# output with the countdown recomputed, using builtins only. Any doubt is a miss.
# Stdin is compared with the digits of cost.total_duration_ms masked: Claude Code (measured
# on 2.1.329) steps that field by the refresh interval on every idle tick, and this script
# never reads it. Anything else that differs is a miss. tests/test.sh guards that the mask
# never changes what _parse_stdin extracts.
# Layout: "tick1 <valid_until> <ttl base|N> <is_1h> <prefix len> <suffix len> <n deps>",
# a config line, one "f<path>" (a regular file older than the cache) or "-<path>" (absent)
# line per input, then prefix, suffix and the masked stdin. Lengths are bytes (LC_ALL=C).
TICK_ON=1; [ "${CLAUDE_STATUSLINE_TICK:-1}" = 0 ] && TICK_ON=0   # env: 0 disables read and write
_tkey=""
# Sets _tkey to $input with the first total_duration_ms value's digits replaced by "#".
# Absent key: _tkey is the stdin itself. Any other shape returns 1 (no caching).
_tick_mask() {
  local k='"total_duration_ms"' pre rest sep
  # ${input#*"$k"} would be quadratic in bash (~1 ms on a 3 KB stdin); %% plus an offset is not.
  pre=${input%%"$k"*}
  [ "${#pre}" = "${#input}" ] && { _tkey=$input; return 0; }
  rest=${input:$((${#pre} + ${#k}))}
  sep=${rest%%[0-9]*}
  case "$sep" in *[!:[:space:]]*|*:*:*) return 1 ;; *:*) ;; *) return 1 ;; esac
  rest=${rest#"$sep"}
  case "$rest" in [0-9]*) ;; *) return 1 ;; esac
  _tkey="$pre$k$sep#${rest#"${rest%%[!0-9]*}"}"
}
_tick_cfg() { _tcfg="${BASH_SOURCE[0]}|${CLAUDE_STATUSLINE_PRICING_CACHE:-/tmp/claude_pricing.txt}"; }

_tick_hit() {
  local r sep sid f t vu base is1h pl sl nd cfg line i=0 g elapsed body
  r=${input#*\"session_id\"}; [ "$r" = "$input" ] && return 1
  sep=${r%%\"*}
  case "$sep" in *[!:[:space:]]*|*:*:*) return 1 ;; *:*) ;; *) return 1 ;; esac
  r=${r#"$sep"}; r=${r#\"}; sid=${r%%\"*}
  case "$sid" in ''|*[!A-Za-z0-9_.-]*|.*) return 1 ;; esac
  f="/tmp/claude_session_${sid}/tick.cache"
  [ -f "$f" ] || return 1
  # A Σ regen in flight lands with its mtime backdated to its scan start: never trust -nt then.
  for g in "/tmp/claude_session_${sid}/model_breakdown.txt".tmp*; do [ -e "$g" ] && return 1; done
  _tick_mask || return 1
  _tick_cfg
  {
    IFS=' ' read -r t vu base is1h pl sl nd || return 1
    [ "$t" = tick1 ] || return 1
    for g in "$vu" "$pl" "$sl" "$nd"; do case "$g" in ''|*[!0-9]*) return 1 ;; esac; done
    case "$base" in N) ;; ''|*[!0-9]*) return 1 ;; esac
    case "$is1h" in 0|1) ;; *) return 1 ;; esac
    [ "$now" -lt "$vu" ] || return 1
    IFS= read -r cfg || return 1
    [ "$cfg" = "$_tcfg" ] || return 1
    while [ "$i" -lt "$nd" ]; do
      IFS= read -r line || return 1
      case "$line" in
        f*) [ -f "${line#f}" ] && [ "$f" -nt "${line#f}" ] || return 1 ;;
        -*) [ -f "${line#-}" ] && return 1 ;;
        *) return 1 ;;
      esac
      i=$((i + 1))
    done
    IFS= read -r -d '' body || :   # 1 at EOF, the normal end
  } < "$f" || return 1
  [ "${#body}" -ge $((pl + sl)) ] || return 1
  [ "${body:$((pl + sl))}" = "$_tkey" ] || return 1
  if [ "$base" = N ]; then elapsed=0; else elapsed=$((now - base)); fi
  _ttl_fmt "$elapsed" "$is1h"
  printf '%s%s%s%s' "${body:0:pl}" "$_ttl_color" "$_ttl_timer" "${body:pl:sl}"
}

if [ "$mode" = stdin ] && [ "$TICK_ON" = 1 ]; then
  _tick_hit && { _dbg "tick cache hit"; exit 0; }
fi
# Full render from here. _tick_vu: the earliest second at which a repeat of this render
# would take another branch (lowered by the idle probe and the cache_log future guard).
_tick_vu=$((now + 300))
_tick_until() { [ "$1" -lt "$_tick_vu" ] && _tick_vu=$1; return 0; }

# Convert ISO 8601 UTC timestamp to epoch seconds (cross-platform: GNU date and BSD date).
iso_to_epoch() {
  local iso="$1" e
  e=$(date -d "$iso" +%s 2>/dev/null) && [ -n "$e" ] && echo "$e" && return
  local clean="${iso%.*Z}"; clean="${clean%Z}"        # strip fractional seconds + Z for BSD date
  date -j -u -f "%Y-%m-%dT%H:%M:%S" "$clean" +%s 2>/dev/null && return
  echo 0
}

# ── Transcript mode: pane → Claude Code pid → session → transcript ──────────────────────
CLAUDE_DIR="${CLAUDE_STATUSLINE_CLAUDE_DIR:-$HOME/.claude}"   # env: tests only

# sessionId of a LIVE Claude Code pid. <claude_dir>/sessions/<pid>.json (CC 2.1.27x+) maps a
# running pid to its session; files of dead pids linger for weeks, hence kill -0. kill -0
# alone trusts a recycled pid (a Mac up for weeks reuses them), so the process must also
# look like Claude Code: "claude" (Linux reports the launcher symlink's name), "node" (npm
# install) or the native build's own file name, a bare version (versions/2.1.295).
_session_of() {
  local comm
  [ -f "$CLAUDE_DIR/sessions/$1.json" ] && kill -0 "$1" 2>/dev/null || return 1
  # /proc read is a builtin (Linux); ps is the portable path (macOS) but a fork per render.
  if [ -r "/proc/$1/comm" ]; then read -r comm < "/proc/$1/comm"
  else comm=$(ps -o comm= -p "$1" 2>/dev/null); fi
  comm="${comm##*/}"
  case "$comm" in
    *[Cc][Ll][Aa][Uu][Dd][Ee]*|node|node\ *|[0-9]*.[0-9]*.[0-9]*) ;;
    *) _dbg "pid $1 is '$comm', not Claude Code: stale sessions file"; return 1 ;;
  esac
  awk '{ buf = buf $0 } END {
    if (match(buf, /"sessionId"[[:space:]]*:[[:space:]]*"[^"]*"/)) {
      v = substr(buf, RSTART, RLENGTH); sub(/^"sessionId"[[:space:]]*:[[:space:]]*"/, "", v)
      sub(/"$/, "", v); print v
    }
  }' "$CLAUDE_DIR/sessions/$1.json" 2>/dev/null
}

# projects/<encoded cwd>/<id>.jsonl. The cwd encoding is Claude Code's (punctuation → "-")
# and is not reimplemented: one bounded find, run only on (re)resolution — callers cache it.
_transcript_of() {
  find "$CLAUDE_DIR/projects" -mindepth 2 -maxdepth 2 -type f -name "$1.jsonl" 2>/dev/null | head -1
}

# Sets session_id + transcript_path for the Claude Code session under tmux pane <pid>.
# Breadth-first below the pane (pgrep -P, depth ≤ 6, ≤ 64 pids) and the SHALLOWEST live
# session wins: a claude started from a shell inside another claude is a child, and the
# outer one is the conversation the pane shows. Cached per pane as
# "<claude_pid>\t<session_id>\t<transcript>" and reused while that pid is alive and its
# sessions file still names the same session (/clear and resume switch sessionId).
_resolve_pane() {
  local pane="$1" cache="/tmp/claude_statusline_pane_$1.txt"
  local cpid="" csid="" cpath="" queue next p depth=0 n=0 sid path
  [ -f "$cache" ] && IFS=$'\t' read -r cpid csid cpath < "$cache"
  if [ -n "$cpid" ] && [ -n "$csid" ] && [ -f "$cpath" ] && [ "$(_session_of "$cpid")" = "$csid" ]; then
    session_id=$csid; transcript_path=$cpath; return 0
  fi
  queue="$pane"
  while [ -n "$queue" ] && [ "$depth" -le 6 ]; do
    next=""
    for p in $queue; do
      n=$((n + 1)); [ "$n" -gt 64 ] && { _dbg "pane $pane: process walk capped at 64 pids"; return 1; }
      sid=$(_session_of "$p")
      if [ -n "$sid" ]; then
        path=$(_transcript_of "$sid")
        # A session that has not written its transcript yet renders nothing; not cached,
        # so the next render retries.
        [ -n "$path" ] || { _dbg "session $sid (pid $p): no transcript yet"; return 1; }
        printf '%s\t%s\t%s\n' "$p" "$sid" "$path" > "${cache}.tmp.$$" 2>/dev/null \
          && mv "${cache}.tmp.$$" "$cache" 2>/dev/null
        session_id=$sid; transcript_path=$path; return 0
      fi
      next="$next $(pgrep -P "$p" 2>/dev/null | tr '\n' ' ')"
    done
    queue=$(echo $next)
    depth=$((depth + 1))
  done
  _dbg "pane $pane: no Claude Code session below it"
  return 1
}

# tmux status rows: rows 0..turn row, then one per Σ row, up to row 4 (tmux hard-codes 5
# rows). Run by the turn row's render only, and only when the wanted value differs from the
# last one this script set on that server: a `set` per render would redraw the bar every
# status-interval. tmux takes "on" for one row; "1" is rejected (tmux 3.4).
# Keyed per tmux socket, not per session: switching to a pane whose session has another
# model count must resize even though neither session's count changed.
_resize() {
  local rows="${1:-0}" want last="" f
  [ "$rows" -gt $((4 - opt_turn)) ] && rows=$((4 - opt_turn))
  want=$((opt_turn + 1 + rows))
  [ "$want" = 1 ] && want=on
  f="/tmp/claude_statusline_status_${opt_socket//[!A-Za-z0-9]/_}.txt"
  [ -f "$f" ] && read -r last < "$f"
  [ "$last" = "$want" ] && return 0
  tmux -S "$opt_socket" set -g status "$want" >/dev/null 2>&1 && echo "$want" > "$f" 2>/dev/null
  return 0
}
# Nothing to render: a pane without Claude Code shrinks the bar to the empty turn row.
_none() {
  [ "$opt_line" = "$opt_turn" ] && [ -n "$opt_socket" ] && _resize 0
  exit 0
}

if [ "$mode" = transcript ]; then
  session_id=""; transcript_path=""
  if [ -n "$opt_transcript" ]; then
    transcript_path="$opt_transcript"; session_id=$(basename "$opt_transcript" .jsonl)
  elif [ -n "$opt_session" ]; then
    session_id="$opt_session"
    case "$session_id" in *[!A-Za-z0-9_.-]*|.*) _dbg "bad session id '$session_id'"; _none ;; esac
    _tp_cache="/tmp/claude_session_${session_id}/transcript_path.txt"
    transcript_path=$(cat "$_tp_cache" 2>/dev/null)
    if [ ! -f "$transcript_path" ]; then
      transcript_path=$(_transcript_of "$session_id")
      [ -n "$transcript_path" ] && mkdir -p "${_tp_cache%/*}" 2>/dev/null \
        && echo "$transcript_path" > "$_tp_cache" 2>/dev/null
    fi
  else
    _resolve_pane "$opt_pane" || _none
  fi
  # session_id names a /tmp state dir: anything but a plain id is refused, not sanitized.
  case "$session_id" in ''|*[!A-Za-z0-9_.-]*|.*) _dbg "bad session id '$session_id'"; _none ;; esac
  [ -f "$transcript_path" ] || { _dbg "no transcript for session $session_id"; _none; }

  # Output filter, attached before anything is printed. --line picks one row (tmux #() keeps
  # only the first line of a command's output, so each status-format row asks for its own);
  # the /compact row is dropped from every selection (it is never rendered here); --tmux maps the SGR codes this script emits to tmux styles: #() output is
  # parsed for #[...] but raw escapes are not interpreted. "#" in content is doubled first.
  _post() {
    local cf="" n=""
    [ "$opt_line" = "$opt_turn" ] && [ -n "$opt_socket" ] && cf="/tmp/claude_statusline_rows.$$.$RANDOM"
    # Σ row k = line - turn row; row 4 is tmux's last and folds every later Σ row into itself.
    awk -v want="$opt_line" -v turn="$opt_turn" -v sep="${DIM} │ ${RESET}" \
        -v cmark="Σ ${CYAN}/compact" -v cf="$cf" '
      NR == 1          { if (want == "" || want == turn) print; next }
      index($0, cmark) { if (want == "") print; next }
      { n++; k = want - turn
        if (want == "") print
        else if (want < 4 && n == k) print
        else if (want == 4 && n >= k) l4 = (l4 == "" ? $0 : l4 sep $0) }
      END { if (l4 != "") print l4; if (cf != "") print n + 0 > cf }'
    if [ -n "$cf" ]; then
      read -r n 2>/dev/null < "$cf"; rm -f "$cf"
      _resize "${n:-0}"
    fi
  }
  _tmux_fmt() {
    local e=$'\033'
    sed -e 's/#/##/g' \
        -e "s/${e}\[0m/#[default]/g"       -e "s/${e}\[1m/#[bold]/g" \
        -e "s/${e}\[2m/#[dim]/g"           -e "s/${e}\[97m/#[fg=brightwhite]/g" \
        -e "s/${e}\[36m/#[fg=cyan]/g"      -e "s/${e}\[32m/#[fg=green]/g" \
        -e "s/${e}\[33m/#[fg=yellow]/g"    -e "s/${e}\[91m/#[fg=brightred]/g" \
        -e "s/${e}\[34m/#[fg=blue]/g"      -e "s/${e}\[[0-9;]*m//g"
  }
  if [ "$opt_tmux" = 1 ]; then
    exec > >(_post | _tmux_fmt)
  elif [ -n "$opt_line" ]; then
    exec > >(_post)
  fi
fi

# Extract every stdin field in ONE awk pass (was ~11 grep|sed pipelines ≈ 55 forks per render).
# Handles compact and pretty-printed JSON by joining all input into one buffer, then matching by
# exact key name. display_name/id are scoped to the model section (effort/output_style also carry
# display_name); used_percentage/context_window_size are scoped to the context_window section
# (Claude Code 2.1.187+ added a rate_limits block whose five_hour/seven_day tiers ALSO carry
# used_percentage — a whole-buffer match would grab a rate-limit % whenever rate_limits is
# serialized before context_window; still true on 2.1.290). Token keys stay whole-buffer: current_usage was top-level
# pre-2.1.187 and nested under context_window after, and a buffer-wide first match by exact key
# (the leading quote stops "input_tokens" matching "cache_*_input_tokens" or "total_input_tokens")
# finds the right value under both layouts. effort.level (2.1.29x: low|medium|high|xhigh|max)
# is scoped to the flat effort object, cut at its closing brace, so a later "level" key can
# never win; older CLIs sent a numeric level there, which the string match ignores.
# Emits 12 newline-separated values in a fixed order —
# empty when a key is absent, so the reads below stay in sync.
_PARSE_AWK='
# >>> PARSE_AWK (tests/test.sh extracts and runs this exact program)
function sval(s, key,   m) {
  if (match(s, "\"" key "\"[[:space:]]*:[[:space:]]*\"[^\"]*\"")) {
    m = substr(s, RSTART, RLENGTH)
    sub("\"" key "\"[[:space:]]*:[[:space:]]*\"", "", m); sub("\".*", "", m)
    return m
  }
  return ""
}
function nval(s, key,   m) {
  if (match(s, "\"" key "\"[[:space:]]*:[[:space:]]*-?[0-9]+\\.?[0-9]*")) {
    m = substr(s, RSTART, RLENGTH); sub(".*:[[:space:]]*", "", m)
    return m
  }
  return ""
}
{ buf = buf $0 " " }
END {
  mi = index(buf, "\"model\"")
  mseg = (mi > 0) ? substr(buf, mi) : ""
  # Scope to the context_window object so a rate_limits.*.used_percentage (CC 2.1.187+)
  # can never win. index() finds the real "context_window" key, not "context_window_size"
  # (the trailing quote in the search string stops that), and substr from there excludes any
  # rate_limits block serialized earlier. Falls back to the whole buffer when the key is
  # absent, preserving pre-2.1.187 behavior.
  ci = index(buf, "\"context_window\"")
  cwseg = (ci > 0) ? substr(buf, ci) : buf
  size = nval(cwseg, "context_window_size")
  print sval(mseg, "display_name")
  print sval(mseg, "id")
  print nval(cwseg, "used_percentage")
  print (size == "" ? "" : int(size / 1000))
  print nval(buf, "total_cost_usd")
  print nval(buf, "input_tokens")
  print nval(buf, "cache_read_input_tokens")
  print nval(buf, "cache_creation_input_tokens")
  print nval(buf, "output_tokens")
  print sval(buf, "session_id")
  print sval(buf, "transcript_path")
  ei = index(buf, "\"effort\"")
  eseg = (ei > 0) ? substr(buf, ei) : ""
  ej = index(eseg, "}"); if (ej > 0) eseg = substr(eseg, 1, ej)
  print sval(eseg, "level")
}
# <<< PARSE_AWK
'

# Transcript mode: the same 12 values, synthesized from the tail of the main transcript.
# Source = the newest main-conversation API response (sub-agent files feed only the Σ rows,
# through the breakdown below). tail -c bounds the read: renders run every few seconds and
# transcripts reach hundreds of MB, while the line we want sits at the end; a tail with no
# such line renders as a fresh session (zeros, model "?").
# Field rules, each mirroring what the hook would send:
# - model_id = message.model, first match (message.model precedes content, and tool_use
#   inputs in content are unescaped objects that can carry their own "model" key). [1m] is
#   kept; pricing_for strips it. The display name is derived later by model_display.
# - tokens: the usage object is the LAST "usage":{ on the line (it follows content). Same
#   iterations rule as SIGMA_AWK: only a non-empty "iterations":[{ scopes the sum to the
#   array; CC 2.1.28x+ writes "iterations":[] everywhere, which reads the top level.
# - ctx: the hook's current_usage is ONE API call, so the context size is in+cr+cw of the
#   last iteration (the last occurrence of each key), not the iteration sum, which counts the
#   re-read prompt once per pass. context_window_size is not in the transcript (CC 2.1.290),
#   so: [1m] suffix → 1M; else CLAUDE_STATUSLINE_CTX_SIZE; else a family table — 5.x and
#   later → 1M, which is what claude.ai sends for them on 2.1.29x with bare ids (every Opus
#   5.5 and Fable 5 hook entry at home: ctx_kb=1000), older → 200k. A gateway or Bedrock can
#   serve a smaller window; the env var is the knob. A call larger than the guess → 1M.
# - a compact_boundary after that line → ctx 0, so the existing postTokens recovery runs.
# - effort = top-level "effort":"<level>", searched only after the usage object: it follows
#   message, and a tool_use input (the Agent tool) can carry its own "effort" key in content.
# - cost stays empty: total_cost_usd exists only on the hook stdin.
_synth() {
  tail -c 4194304 "$transcript_path" 2>/dev/null | awk -v sid="$session_id" \
    -v tp="$transcript_path" -v ctxsize="${CLAUDE_STATUSLINE_CTX_SIZE:-}" '
# >>> TRANSCRIPT_MODE (tests/test.sh extracts and runs this exact program)
function sumf(s, name,   t, f, tot) {
  tot = 0; t = s
  while (match(t, "\"" name "\":[0-9]+")) {
    f = substr(t, RSTART, RLENGTH); sub(".*:", "", f); tot += f + 0
    t = substr(t, RSTART + RLENGTH)
  }
  return tot
}
function lastf(s, name,   t, f, v) {
  v = 0; t = s
  while (match(t, "\"" name "\":[0-9]+")) {
    f = substr(t, RSTART, RLENGTH); sub(".*:", "", f); v = f + 0
    t = substr(t, RSTART + RLENGTH)
  }
  return v
}
function lasts(s, name,   t, f, v) {
  v = ""; t = s
  while (match(t, "\"" name "\":\"[^\"]*\"")) {
    f = substr(t, RSTART, RLENGTH); sub("^\"" name "\":\"", "", f); sub("\"$", "", f); v = f
    t = substr(t, RSTART + RLENGTH)
  }
  return v
}
/"type":"assistant"/ && /"role":"assistant"/ && /"usage":[{]/ {
  if (index($0, "\"model\":\"<synthetic>\"") || index($0, "\"type\":\"progress\"")) next
  last = $0; compacted = 0; next
}
/"subtype":"compact_boundary"/ { compacted = 1 }
END {
  model_id = ""; in_t = 0; cr = 0; cw = 0; out = 0; used = 0; effort = ""
  if (last != "") {
    if (match(last, /"model":"[^"]*"/)) model_id = substr(last, RSTART + 9, RLENGTH - 10)
    u = last; while ((p = index(u, "\"usage\":{")) > 0) { useg = substr(u, p); u = substr(u, p + 9) }
    seg = useg
    p = index(useg, "\"iterations\":[{")
    if (p > 0) { seg = substr(useg, p); q = index(seg, "]"); if (q > 0) seg = substr(seg, 1, q) }
    in_t = sumf(seg, "input_tokens"); cr = sumf(seg, "cache_read_input_tokens")
    cw = sumf(seg, "cache_creation_input_tokens"); out = sumf(seg, "output_tokens")
    used = lastf(seg, "input_tokens") + lastf(seg, "cache_read_input_tokens") \
         + lastf(seg, "cache_creation_input_tokens")
    effort = lasts(useg, "effort")
  }
  if (index(model_id, "[1m]") > 0) size = 1000000
  else if (ctxsize + 0 > 0) size = ctxsize + 0
  else if (model_id ~ /^claude-(opus|sonnet|haiku|fable|mythos)-([5-9]|[1-9][0-9])/) size = 1000000
  else size = 200000
  if (used > size && size < 1000000) size = 1000000
  print ""
  print model_id
  printf "%.2f\n", (compacted ? 0 : used * 100 / size)
  print int(size / 1000)
  print ""
  print in_t; print cr; print cw; print out
  print sid; print tp
  print effort
}
# <<< TRANSCRIPT_MODE
'
}

# The synthesized values are a pure function of the transcript, so cache them keyed on its
# size+mtime (plus the context-size override): idle renders, the common case at a 2s tmux
# status-interval, then cost two stats and a cat instead of a 4 MB tail through awk.
_synth_cached() {
  local c="/tmp/claude_session_${session_id}/transcript_synth.cache" key k
  key="$(stat -c '%s:%Y' "$transcript_path" 2>/dev/null || stat -f '%z:%m' "$transcript_path" 2>/dev/null):${CLAUDE_STATUSLINE_CTX_SIZE:-}"
  [ -f "$c" ] && IFS= read -r k < "$c"
  if [ "$k" = "$key" ]; then
    tail -n +2 "$c"
  else
    mkdir -p "${c%/*}" 2>/dev/null
    if { echo "$key"; _synth; } > "${c}.tmp.$$" 2>/dev/null && mv "${c}.tmp.$$" "$c" 2>/dev/null; then
      tail -n +2 "$c"
    else
      rm -f "${c}.tmp.$$" 2>/dev/null; _synth
    fi
  fi
}

# Hook mode: awk exec'd straight from the command substitution (one fork; a function or a
# pipe there costs one or two more). Transcript mode keeps the process substitution.
_read12() {
  read -r model
  read -r model_id
  read -r ctx_pct
  read -r ctx_kb
  read -r cost
  read -r tok_fresh
  read -r tok_cr
  read -r tok_cw
  read -r tok_out
  read -r session_id
  read -r transcript_path
  read -r effort
}
if [ "$mode" = stdin ]; then
  _parsed=$(awk "$_PARSE_AWK" <<< "$input")
  _read12 <<< "$_parsed"
else
  _read12 < <(_synth_cached)
fi

model="${model:-?}"
ctx_pct="${ctx_pct:-0}"
ctx_kb="${ctx_kb:-0}"
cost="${cost:-0}"
tok_fresh="${tok_fresh:-0}"
tok_cr="${tok_cr:-0}"
tok_cw="${tok_cw:-0}"
tok_out="${tok_out:-0}"
session_id="${session_id:-default}"

# Fresh session: harness used_percentage is stale until the first API call.
# When all current_usage tokens are 0, no turn has completed — treat as 0.
# CC 2.1.290 sends current_usage:null and used_percentage:null there instead (both fall
# through to the 0 defaults above), and a resumed session sends zeros; kept for older CLIs.
if [ "$tok_out" = "0" ] && [ "$tok_fresh" = "0" ] && [ "$tok_cr" = "0" ]; then
  ctx_pct=0
fi

# Derive a friendly display name from an API model ID.
# Handles all current and future Claude models without hardcoding versions.
model_display() {
  local id="$1" family ver minor
  id="${id%%\[*}"   # strip context-beta suffix: claude-fable-5[1m] → claude-fable-5

  # New-gen IDs: claude-{family}-{major}[-minor][-YYYYMMDD][...]
  # e.g. claude-opus-4-7-20260416  →  Opus 4.7
  if [[ "$id" =~ ^claude-(opus|sonnet|haiku|fable|mythos)-([0-9].*)$ ]]; then
    family="${BASH_REMATCH[1]}"
    ver="${BASH_REMATCH[2]}"
    ver=$(echo "$ver" | sed -E 's/-[0-9]{8}.*//')  # strip date suffix
    ver="${ver//-/.}"                                # hyphens → dots
    case "$family" in opus) family="Opus";; sonnet) family="Sonnet";; haiku) family="Haiku";; fable) family="Fable";; mythos) family="Mythos";; esac
    echo "$family $ver"
    return
  fi

  # Old-gen IDs: claude-3[-minor]-{family}[-YYYYMMDD]
  # e.g. claude-3-5-sonnet-20241022  →  Sonnet 3.5
  if [[ "$id" =~ ^claude-3(-([0-9]+))?-(opus|sonnet|haiku) ]]; then
    minor="${BASH_REMATCH[2]}"
    family="${BASH_REMATCH[3]}"
    case "$family" in opus) family="Opus";; sonnet) family="Sonnet";; haiku) family="Haiku";; esac
    [ -n "$minor" ] && echo "$family 3.$minor" || echo "$family 3"
    return
  fi

  # Already a display name from harness JSON ("Opus 4.7"), or unknown — pass through
  echo "$id"
}
# Transcript mode has only the id; the hook sends display_name alongside it.
[ "$mode" = transcript ] && [ -n "$model_id" ] && model=$(model_display "$model_id")

# Pricing: base_input output cache_read cache_write_5m cache_write_1h (USD per million tokens).
# Live rates read from /tmp/claude_pricing.txt if refresh-pricing.sh has run (requires jq).
# Cache rates are per model, not fixed multiples: Opus 5.5 reads cost 0.05x of base and
# Fable 5.1 / Mythos 5.1 reads 0.025x, while older models keep read=0.10x, write_5m=1.25x,
# write_1h=2.00x. A cache line without columns 4-6 (written by an older refresh-pricing.sh)
# or a fallback row without them gets those classic multipliers.
# One variable for every reader: the Σ render cache key stats this same file, so a test that
# overrides the path can never reuse rows cached under the real file's mtime.
PRICING_CACHE="${CLAUDE_STATUSLINE_PRICING_CACHE:-/tmp/claude_pricing.txt}"  # env: tests only
pricing_for() {
  local cache="$PRICING_CACHE"
  local model_id="$1"
  local norm_id
  norm_id=$(echo "$model_id" | sed -E 's|^anthropic/||; s|\[[^]]*\]$||; s|-[0-9]{8}$||')

  local rates=""
  if [ -f "$cache" ]; then
    rates=$(grep -m1 "^${norm_id} " "$cache" | awk '{ if (NF >= 6) print $2, $3, $4, $5, $6; else print $2, $3 }')
  fi
  [ -z "$rates" ] && rates=$(_pricing_fallback "$model_id")
  echo "$rates" | awk '{ if (NF >= 5) print $1, $2, $3, $4, $5
                         else print $1, $2, $1 * 0.10, $1 * 1.25, $1 * 2.00 }'
}

_pricing_fallback() {
  local model_id="$1"

  # Fallback: family pattern match on the original model id, used when the LiteLLM cache
  # is missing (no jq, offline) or lacks the id. LiteLLM lists claude-fable-5(-1) and
  # claude-mythos-5(-1) at $10/$50 per Mtok since at least 2026-10 (it did not in 2026-06).
  # An unknown family gets Sonnet rates: a deliberate middle guess, not a known price.
  # Per-model rows first (case takes the first match). Opus 5.5, Sonnet 5.x and the x.1
  # cache-read rates: LiteLLM 2026-10, confirmed to the micro-dollar against the CC 2.1.290
  # harness total for Opus 5.5 ($0.20/M reads) and Sonnet 5 (classic multipliers).
  case "$model_id" in
    *opus-5-5*)                echo "4.00 20.00 0.20 5.00 8.00" ;;
    *sonnet-5*)                echo "2.00 10.00" ;;
    *fable-5-1*|*mythos-5-1*)  echo "10.00 50.00 0.25 12.50 20.00" ;;
    *opus*|*Opus*)     echo "5.00 25.00" ;;
    *sonnet*|*Sonnet*) echo "3.00 15.00" ;;
    *haiku*|*Haiku*)   echo "1.00 5.00"  ;;
    *fable*|*Fable*)   echo "10.00 50.00" ;;
    *mythos*|*Mythos*) echo "10.00 50.00" ;;
    *)                 echo "3.00 15.00" ;;
  esac
}

# Format token count
fmt_tok() {
  local n=$1
  if [ "$n" -ge 1000000 ]; then
    echo "$(echo "$n" | awk '{printf "%.1fM", $1/1000000}')"
  elif [ "$n" -ge 10000 ]; then
    echo "$(echo "$n" | awk '{printf "%dk", int($1/1000+0.5)}')"
  elif [ "$n" -ge 1000 ]; then
    echo "$(echo "$n" | awk '{printf "%.1fk", $1/1000}')"
  else
    echo "$n"
  fi
}

# fmt_tok into _ft without a fork. Integer rounding gives the same text as the awk printf
# except on an exact decimal tie, where %.1f rounds the binary double (1.25 → 1.2, 1.05 →
# 1.1): those values, and anything longer than 15 digits, take fmt_tok itself. A value that
# is not a plain digit string fails every [ -ge ] in fmt_tok and prints as is; so here.
fmt_tok_v() {
  local n=$1 v q
  case "$n" in ''|*[!0-9]*) _ft=$n; return ;; esac
  [ "${#n}" -gt 15 ] && { _ft=$(fmt_tok "$n"); return; }
  v=$((10#$n))
  if [ "$v" -ge 1000000 ]; then
    [ $((v % 100000)) -eq 50000 ] && { _ft=$(fmt_tok "$n"); return; }
    q=$(((v + 50000) / 100000)); printf -v _ft '%d.%dM' $((q / 10)) $((q % 10))
  elif [ "$v" -ge 10000 ]; then
    # int(n/1000 + 0.5): a .5 quotient is exact in binary, so no tie case here.
    printf -v _ft '%dk' $(((v + 500) / 1000))
  elif [ "$v" -ge 1000 ]; then
    [ $((v % 100)) -eq 50 ] && { _ft=$(fmt_tok "$n"); return; }
    q=$(((v + 50) / 100)); printf -v _ft '%d.%dk' $((q / 10)) $((q % 10))
  else
    _ft=$n
  fi
}

# Format cost
fmt_c() {
  echo "$1" | awk '{
    if ($1 < 0.0001) printf "$0"
    else if ($1 < 0.01)  printf "$%.4f", $1
    else if ($1 < 1)     printf "$%.3f", $1
    else                 printf "$%.2f", $1
  }'
}

# State dir per session (defined early so the compact-boundary cache below can live here).
STATE_DIR="/tmp/claude_session_${session_id}"
[ -d "$STATE_DIR" ] || mkdir -p "$STATE_DIR" 2>/dev/null
# Tick cache start marker, created before any state file is read: its mtime is this render's
# start, and the cache is written at the end only if every input is still strictly older
# than it. A Σ regen already in flight would later install a breakdown backdated to its scan
# start, before this marker, so no marker (and no cache) then.
_tick_m=""
if [ "$mode" = stdin ] && [ "$TICK_ON" = 1 ]; then
  _tick_m="${STATE_DIR}/tick.cache.tmp.$$"
  for _g in "${STATE_DIR}/model_breakdown.txt".tmp*; do [ -e "$_g" ] && _tick_m=""; done
  [ -n "$_tick_m" ] && { : > "$_tick_m" 2>/dev/null || _tick_m=""; }
fi
# Turn state (turn marker, cache_log) is per mode. The hook and a tmux bar can render the
# same session at once, and they read tok_out from different sources (stdin current_usage vs
# the last transcript line, which can lag or differ on multi-iteration turns): sharing the
# marker would flap the turn gate between them and restart the ttl on every render. The Σ
# breakdown and its caches below are pure functions of the files and stay shared.
TURN_DIR="$STATE_DIR"
[ "$mode" = transcript ] && TURN_DIR="${STATE_DIR}/transcript" && { [ -d "$TURN_DIR" ] || mkdir -p "$TURN_DIR" 2>/dev/null; }
LAST_STATE="${TURN_DIR}/last_api.ts"
SESSION_COST="${STATE_DIR}/session_cost.txt"
MODEL_BREAKDOWN="${STATE_DIR}/model_breakdown.txt"  # space-delimited, 16 cols: see the Σ render
COMPACT_STATE="${STATE_DIR}/compact_cost.txt"       # see the /compact cost capture below

# Local Σ sum (top-line fallback cost) and the /compact state, read with builtins up front so
# the number formatting below is one awk call. The Σ render rewrites SESSION_COST later in a
# render, after the top line has used it; the same order as before.
local_cost_val=""
[ -f "$SESSION_COST" ] && { IFS= read -r -d '' local_cost_val < "$SESSION_COST" || :; }
local_cost_val=${local_cost_val//[[:space:]]/}   # was: cat | tr -d '[:space:]'
compact_count=0; compact_total=0; _cc_prev_cost=""; _cc_prev_floor=""; _cc_line=""
if [ "$mode" = stdin ] && [ -f "$COMPACT_STATE" ]; then
  IFS= read -r _cc_line < "$COMPACT_STATE"
  read -r compact_count compact_total _cc_prev_cost _cc_prev_floor <<< "$_cc_line"
fi
compact_count="${compact_count:-0}"; compact_total="${compact_total:-0}"

# One awk for every float the line needs (was one echo|awk per value, three forks each).
# Each expression is the previous per-value program unchanged, on the same input field.
# Output: ctx% rounded, cache hit %, harness cost %.6f, harness>0, local>0, then fmt_c of
# the harness cost, the local cost and the /compact total.
_nums=$(awk '
function fc(v) {
  if (v < 0.0001) return "$0"
  else if (v < 0.01) return sprintf("$%.4f", v)
  else if (v < 1) return sprintf("$%.3f", v)
  return sprintf("$%.2f", v)
}
{ printf "%d\n", $1 + 0.5
  total = $2 + $3 + $4
  if (total > 0) printf "%d\n", ($3 / total) * 100; else print "0"
  printf "%.6f\n", $5 + 0
  h = ($5 + 0 > 0) ? 1 : 0; print h
  h = ($6 + 0 > 0) ? 1 : 0; print h
  print fc($5); print fc($6); print fc($7) }' \
  <<< "$ctx_pct $tok_fresh $tok_cr $tok_cw $cost ${local_cost_val:-0} $compact_total")
{ read -r ctx_pct; read -r cache_pct; read -r _cc_now; read -r have_harness; read -r have_local
  read -r _fc_cost; read -r _fc_local; read -r _fc_compact; } <<< "$_nums"
[ -n "$local_cost_val" ] || have_local=0

# The window the percentage is measured against. CC 2.1.35x auto-compacts some 1M models at a
# smaller window (400k for Opus 5.6) and computes used_percentage from that window, but
# context_window_size stays the model's full size and no stdin field, state file or transcript
# line carries the window. So derive it: tokens / percentage, whose rounding leaves a range
# (at 47% of 400k: 397k-406k), and take the roundest size in it. The full size stays when it
# explains the percentage to within a point. Below about 5% the range is too wide to be
# exact; a session's system prompt alone is past that. 100k is the CLI's minimum window.
# ctx_window.txt keeps "<model id> <kb>" for the renders after /compact, where the CLI sends 0%.
if [ "$mode" = stdin ]; then
  _w_file="${TURN_DIR}/ctx_window.txt"; _w_old=""
  [ -f "$_w_file" ] && read -r _w_old < "$_w_file" 2>/dev/null
  _w_tok=$((tok_fresh + tok_cr + tok_cw))
  if [ "$ctx_pct" -gt 0 ] && [ "$ctx_pct" -lt 100 ] && [ "$_w_tok" -gt 0 ] && [ "$ctx_kb" -gt 100 ]; then
    _w_diff=$((_w_tok / (ctx_kb * 10) - ctx_pct))
    if [ "$_w_diff" -lt -1 ] || [ "$_w_diff" -gt 1 ]; then
      _w_lo=$((_w_tok * 200 / (2 * ctx_pct + 1))); _w_hi=$((_w_tok * 200 / (2 * ctx_pct - 1)))
      for _w_step in 100000 50000 10000 1000; do
        _w=$(((_w_tok * 100 / ctx_pct + _w_step / 2) / _w_step * _w_step))
        [ "$_w" -ge "$_w_lo" ] && [ "$_w" -le "$_w_hi" ] || continue
        [ "$_w" -ge 100000 ] && [ "$_w" -lt "${ctx_kb}000" ] && ctx_kb=$((_w / 1000))
        break
      done
    fi
    [ "$_w_old" = "$model_id $ctx_kb" ] || echo "$model_id $ctx_kb" > "$_w_file" 2>/dev/null
  elif [ "$ctx_pct" = 0 ] && [ -n "$model_id" ] && [ "${_w_old% *}" = "$model_id" ]; then
    _w=${_w_old##* }
    case "$_w" in ''|*[!0-9]*) ;; *) [ "$_w" -ge 100 ] && [ "$_w" -lt "$ctx_kb" ] && ctx_kb=$_w ;; esac
  fi
fi

if [ "$ctx_pct" -lt 50 ]; then ctx_color=$GREEN
elif [ "$ctx_pct" -lt 80 ]; then ctx_color=$YELLOW
else ctx_color=$RED; fi

# Locate the most recent compact_boundary in the transcript (always, not just when ctx_pct==0).
# Used for ctx% recovery and for the cache_log floor that guards stale pre-compact entries.
# A bare grep would rescan the whole transcript (multi-MB in long sessions) on every 1s render,
# yet the boundary only changes when a compaction occurs. Cache the matched line keyed on the
# transcript's size+mtime and re-scan only when the file changes; idle renders reuse the cache.
_compact_line=""
if [ -n "$transcript_path" ] && [ -f "$transcript_path" ]; then
  _bcache="${STATE_DIR}/compact_boundary.cache"
  _tstat=$(stat -c '%s:%Y' "$transcript_path" 2>/dev/null || stat -f '%z:%m' "$transcript_path" 2>/dev/null)
  _bkey=""; _bval=""
  [ -f "$_bcache" ] && IFS=$'\t' read -r _bkey _bval < "$_bcache"
  if [ -n "$_tstat" ] && [ "$_tstat" = "$_bkey" ]; then
    _compact_line="$_bval"
  else
    # grep -a: transcripts can contain NUL crash-padding blocks (unclean-shutdown
    # zero-fill). Plain GNU grep flips to binary mode at the first NUL and silently
    # suppresses every match after it — a boundary logged past a padding block would
    # be invisible and the compact floor stuck at an older compact.
    _compact_line=$(grep -a '"subtype":"compact_boundary"' "$transcript_path" 2>/dev/null | tail -1)
    if [ -n "$_tstat" ]; then
      printf '%s\t%s\n' "$_tstat" "$_compact_line" > "${_bcache}.tmp" 2>/dev/null \
        && mv "${_bcache}.tmp" "$_bcache" 2>/dev/null
    fi
  fi
fi

# cache_log floor: any cache_log entry written before the most recent compact is stale —
# /compact rewrites conversation history, which invalidates Anthropic's prompt cache.
compact_floor_ts=0
if [ -n "$_compact_line" ]; then
  _compact_iso=$(echo "$_compact_line" \
    | grep -oE '"timestamp"[[:space:]]*:[[:space:]]*"[^"]*"' \
    | head -1 | grep -oE '"[^"]*"$' | tr -d '"')
  [ -n "$_compact_iso" ] && compact_floor_ts=$(iso_to_epoch "$_compact_iso")
fi

# Post-/compact ctx% recovery: harness resets used_percentage to 0, but the JSONL records
# the real surviving context size in compact_boundary.compactMetadata.postTokens.
ctx_post=""
if [ "$ctx_pct" = "0" ] && [ -n "$_compact_line" ]; then
  ctx_post=$(echo "$_compact_line" \
    | grep -oE '"postTokens"[[:space:]]*:[[:space:]]*[0-9]+' \
    | grep -oE '[0-9]+$')
fi

if [ -n "$ctx_post" ] && [ "$ctx_post" -gt 0 ]; then
  ctx_pct_calc=$(awk -v p="$ctx_post" -v w="${ctx_kb}000" 'BEGIN {
    if (w > 0) printf "%d", (p * 100) / w; else printf "0"
  }')
  if [ "$ctx_pct_calc" -lt 50 ]; then ctx_color=$GREEN
  elif [ "$ctx_pct_calc" -lt 80 ]; then ctx_color=$YELLOW
  else ctx_color=$RED; fi
  ctx_str="ctx ${ctx_color}${ctx_pct_calc}%${RESET}${DIM}/${ctx_kb}k${RESET}"
else
  ctx_str="ctx ${ctx_color}${ctx_pct}%${RESET}${DIM}/${ctx_kb}k${RESET}"
fi

if [ "$cache_pct" -gt 80 ]; then hit_color=$GREEN
elif [ "$cache_pct" -gt 40 ]; then hit_color=$YELLOW
else hit_color=$RED; fi

# /compact cost capture. Claude Code folds the /compact summarization cost into
# cost.total_cost_usd (verified empirically: total_cost_usd steps up by the exact
# compaction cost at the render where a new compact_boundary appears). The transcript
# carries no cost fields, so the only source is the live harness total. We track the
# harness total across renders and, when a new compact floor appears, attribute the cost
# rise since the last completed turn to that compaction (see the baseline note below).
# State (single line): "<count> <total_cost> <prev_cost> <prev_floor>"
# COMPACT_STATE, its four fields and _cc_now (cost as %.6f) are read/computed above.
# LAST_STATE fields as `cut -d: -f1/2/3` printed them, without forks: a line with no ":" is
# every field. A file of more than one line (never written by this script) takes cut itself.
_ls_read() {
  local all=""
  _ls_f1=""; _ls_f2=""; _ls_f3=""
  [ -f "$LAST_STATE" ] || return 0
  IFS= read -r -d '' all < "$LAST_STATE" || :
  all=${all%$'\n'}
  case "$all" in
    *$'\n'*)
      _ls_f1=$(cut -d: -f1 "$LAST_STATE" 2>/dev/null); _ls_f2=$(cut -d: -f2 "$LAST_STATE" 2>/dev/null)
      _ls_f3=$(cut -d: -f3 "$LAST_STATE" 2>/dev/null) ;;
    *:*)
      _ls_f1=${all%%:*}; all=${all#*:}; _ls_f2=${all%%:*}
      case "$all" in *:*) all=${all#*:}; _ls_f3=${all%%:*} ;; esac ;;
    *) _ls_f1=$all; _ls_f2=$all; _ls_f3=$all ;;
  esac
}
_cc_floor="${compact_floor_ts:-0}"
_cc_captured=0
# Hook mode only: the capture needs the harness total, which the transcript never carries
# (CC 2.1.290). Transcript mode would count every compaction at $0 and print a bogus row.
if [ "$mode" = stdin ]; then
  # Only count once we have a prior baseline (don't retroactively price compacts that
  # predate this feature — their deltas were never captured). A non-zero floor change
  # since the last render means a new compaction just completed.
  if [ -n "$_cc_prev_floor" ] && [ "$_cc_floor" != "$_cc_prev_floor" ] && [ "$_cc_floor" != "0" ]; then
    # Baseline = cost at the last completed turn, not the previous render. A long compaction
    # (seconds to minutes) makes the harness bump total_cost_usd a render or two BEFORE the
    # compact_boundary line lands in the transcript, so the previous render already shows the
    # higher cost and a render-to-render delta collapses to 0. The last *turn* cost is a stable
    # pre-compact anchor — nothing meaningful bills between a turn and a compaction except the
    # compaction itself (plus negligible internal Haiku). LAST_STATE col 3 holds it; fall back
    # to the previous render's cost for pre-upgrade sessions that haven't rewritten LAST_STATE.
    _cc_captured=1
    _ls_read; _cc_base=$_ls_f3
    [ -z "$_cc_base" ] && _cc_base="${_cc_prev_cost:-$_cc_now}"
    _cc_delta=$(awk -v a="$_cc_now" -v b="$_cc_base" 'BEGIN{d=a-b; if(d<0)d=0; printf "%.6f", d}')
    compact_count=$((compact_count + 1))
    compact_total=$(awk -v a="$compact_total" -v b="$_cc_delta" 'BEGIN{printf "%.6f", a+b}')
    # Advance the turn baseline (LAST_STATE col 3) to the post-compaction cost so a *subsequent*
    # compaction with no real turn in between measures only its own incremental cost, not this
    # one's again. Preserve cols 1-2 (tok_out, ts) so turn detection and the TTL base are intact.
    if [ -f "$LAST_STATE" ]; then
      _ls1=$_ls_f1; _ls2=$_ls_f2
      echo "${_ls1:-0}:${_ls2:-$now}:${_cc_now}" > "${LAST_STATE}.tmp" && mv "${LAST_STATE}.tmp" "$LAST_STATE"
    fi
  fi
  # Rewritten only when the line changes: an unchanged rewrite every render would leave the
  # tick cache (which must be strictly newer than this file) one render behind forever.
  _cc_new="${compact_count} ${compact_total} ${_cc_now} ${_cc_floor}"
  if [ "$_cc_new" != "$_cc_line" ] || [ ! -f "$COMPACT_STATE" ]; then
    echo "$_cc_new" > "${COMPACT_STATE}.tmp" && mv "${COMPACT_STATE}.tmp" "$COMPACT_STATE"
  fi
  [ "$_cc_captured" = 1 ] && _fc_compact=$(fmt_c "$compact_total")
fi

prev_tout="-1"
prev_ts=$now
_ls_exists=0
if [ -f "$LAST_STATE" ]; then
  _ls_exists=1
  _ls_read; prev_tout=$_ls_f1; prev_ts=$_ls_f2
fi

# Model-family prefix used BOTH to tag new cache_log entries (write path, below) and to
# filter them when reading back (per-model ttl/ctx, further down). Deriving tag and filter
# from the same stdin value makes them consistent by construction. The tag used to come
# from the transcript's last assistant line instead — but that line lags the live session
# (appends to multi-hundred-MB transcripts trail the stdin usage update by whole turns)
# and predates any mid-session model switch, so entries got tagged with the PREVIOUS
# model. The reader, filtering by the active model, then matched nothing, and the ttl
# froze at the 5m tier showing "expired(0)" while real 1h cache writes were happening.
# model_id may be an alias like "opusplan" rather than a real Claude model ID, so derive
# the prefix from display_name ("Opus 4.7" → "claude-opus") when the family is known.
case "$model" in
  Opus*)   _cache_filter="claude-opus" ;;
  Sonnet*) _cache_filter="claude-sonnet" ;;
  Haiku*)  _cache_filter="claude-haiku" ;;
  Fable*)  _cache_filter="claude-fable" ;;
  Mythos*) _cache_filter="claude-mythos" ;;
  *)       _cache_filter="${model_id%%\[*}" ;;  # unknown display name: fall back to the
           # stdin id, stripped of a [1m]-style context-beta suffix. Tag and filter still
           # agree; at worst the family-scoped transcript grep below finds no line.
esac
_cache_filter="${_cache_filter:-unknown}"

# Σ breakdown regen — decide-and-spawn, shared by two call sites: per-turn inside the
# turn gate (as always) and the idle-render probe after it. Background Workflow fleets
# (CC 2.1.2xx) append subagent JSONLs and bill into the harness total for many minutes
# without any main-loop turn — regen gated on turns alone froze the local Σ for a
# fleet's whole duration. Ends by stamping MB_PROBE, which rate-limits the idle probe.
# MB_PROBE holds the epoch second of the last probe, written with a builtin redirection
# (was touch + stat: three forks). An empty file (an older script's touch) reads by mtime.
MB_PROBE="${STATE_DIR}/mb_probe.ts"
_mb_spawned=0   # a regen this render started: its result lands later, so no tick cache
mb_regen_check() {
  # Per-model breakdown from JSONL files (parent + sub-agents)
  if [ -n "$transcript_path" ] && [ -f "$transcript_path" ]; then
    # basename/dirname by expansion: transcript_path is a regular file's path here.
    session_uuid=${transcript_path##*/}
    [ "$session_uuid" != .jsonl ] && session_uuid=${session_uuid%.jsonl}
    case "$transcript_path" in
      */*) project_dir=${transcript_path%/*}; [ -n "$project_dir" ] || project_dir=/ ;;
      *)   project_dir=. ;;
    esac
    subagent_dir="${project_dir}/${session_uuid}/subagents"

    # Σ regen throttle. Every regen rescans every JSONL (parent + subagents) — hundreds of
    # MB in long sessions — and this gate fires several times per streaming turn, so naive
    # respawning stacks concurrent full-corpus scans. Sweep regen scratch first: each
    # regen writes through a unique .tmp.<pid> (plus a .s scan-start marker), so scratch
    # younger than 600s means a regen is already in flight — don't stack another. Older
    # scratch (and any bare .tmp from an older statusline) is a leftover of a killed
    # render — remove it. Unique names make sweeping a slow-but-live regen benign: its
    # mv target is gone, so it just discards its result; it can never install another
    # regen's half-written file.
    _mb_inflight=0
    for _t in "${MODEL_BREAKDOWN}.tmp" "${MODEL_BREAKDOWN}".tmp.*; do
      [ -e "$_t" ] || continue
      _tm=$(stat -c '%Y' "$_t" 2>/dev/null || stat -f '%m' "$_t" 2>/dev/null)
      if [ -n "$_tm" ] && [ "$((now - _tm))" -lt 600 ]; then
        _mb_inflight=1
      else
        rm -f "$_t" 2>/dev/null
      fi
    done

    # Regen only when there is new data: the parent transcript OR any subagent JSONL
    # newer than the breakdown. Subagent fleets grow without the parent being appended —
    # keying on the parent's mtime alone would silently leave their cost out of Σ. The
    # finished breakdown's mtime is backdated to its scan START (the touch -r below), so
    # lines appended while a scan was already reading still compare newer and re-arm the
    # next regen instead of being shadowed forever.
    _regen=0
    if [ ! -s "$MODEL_BREAKDOWN" ] || [ "$transcript_path" -nt "$MODEL_BREAKDOWN" ]; then
      _regen=1
    elif [ -d "$subagent_dir" ] && \
         [ -n "$(find "$subagent_dir" -type f -name 'agent-*.jsonl' -newer "$MODEL_BREAKDOWN" 2>/dev/null | head -1)" ]; then
      _regen=1
    fi
    [ "$_mb_inflight" = 1 ] && _regen=0

    if [ "$_regen" = 1 ]; then
      # Collect all files: parent JSONL + sub-agent JSONLs (recursively).
      # Subagents nest: inline Agent-tool subagents land in subagents/agent-*.jsonl,
      # while ultracode/Workflow fleets land in subagents/workflows/wf_*/agent-*.jsonl.
      # A non-recursive glob misses the nested fleets, so their (often large) cost never
      # folds into the per-model Σ. find(1) catches every depth and is portable (BSD + GNU).
      jsonl_files=("$transcript_path")
      if [ -d "$subagent_dir" ]; then
        while IFS= read -r f; do
          [ -n "$f" ] && jsonl_files+=("$f")
        done < <(find "$subagent_dir" -type f -name 'agent-*.jsonl' 2>/dev/null)
      fi

      # Parse JSONL with awk: deduplicate by uuid and message.id, group by model and origin
      # Output: one line per model, 16 columns (main sums, sub-agent sums, agent count)
      _mb_tmp="${MODEL_BREAKDOWN}.tmp.$$"
      _mb_spawned=1
      ( : > "${_mb_tmp}.s"
        awk '
# >>> SIGMA_AWK (tests/test.sh extracts and runs this exact program)
# Sum every occurrence of "<name>":<int> within s. CC 2.1.2xx usage lines can carry an
# iterations[] array of per-API-call usage objects whose TOP-LEVEL fields cover only one
# iteration — token fields must be summed across the segment, not first-matched, or
# multi-iteration turns (retries/multi-pass) silently undercount.
function sumf(s, name,   t, f, tot) {
  tot = 0; t = s
  while (match(t, "\"" name "\":[0-9]+")) {
    f = substr(t, RSTART, RLENGTH); sub(".*:", "", f); tot += f + 0
    t = substr(t, RSTART + RLENGTH)
  }
  return tot
}
function add(m, main, file, i, r, c5, c1, o, w, f) {
  seen_model[m] = 1
  if (main) {
    in_sum[m] += i; cr_sum[m] += r; cw5m_sum[m] += c5; cw1h_sum[m] += c1
    out_sum[m] += o; web_sum[m] += w; fetch_sum[m] += f
  } else {
    a_in[m] += i; a_cr[m] += r; a_cw5m[m] += c5; a_cw1h[m] += c1
    a_out[m] += o; a_web[m] += w; a_fetch[m] += f
    agent_seen[m, file] = 1
  }
}
# Origin: the parent transcript is the first file argument; every other file is one
# sub-agent (agent-*.jsonl). Sums are kept per (model, origin) so the render can show what
# sub-agents cost apart from the main conversation; the harness total (and /usage) cannot.
# The fingerprint fallback below compares consecutive lines, so it restarts per file.
FNR == 1 { is_main = (FILENAME == ARGV[1]); prev_fingerprint = "" }
/"role":"assistant"/ && /"usage"/ && /"model":"claude-/ {
  uuid = ""
  if (match($0, /"uuid":"[^"]*"/)) {
    f = substr($0, RSTART, RLENGTH); gsub(/"uuid":"/, "", f); gsub(/"$/, "", f); uuid = f
  }
  if (uuid == "" || uuid in seen) next
  seen[uuid] = 1

  model = ""
  if (match($0, /"model":"claude-[^"]*"/)) {
    f = substr($0, RSTART, RLENGTH); gsub(/"model":"/, "", f); gsub(/"$/, "", f); model = f
  }
  if (model == "") next

  # Token scope: when iterations[] is present, sum within the array segment only —
  # the top-level keys (which precede it in key order) reflect a single iteration.
  # Without iterations, seg is the whole line and each key occurs once, so sumf
  # equals the old first-match (behavior-preserving for pre-2.1.2xx transcripts).
  # First "]" closes the array: elements only nest {} objects. Only a NON-EMPTY array
  # ("iterations":[{) scopes the segment: CC 2.1.28x+ writes "iterations":[] on every
  # main and sub-agent line, and scoping to that literal summed every field to 0 — the
  # Σ row of the main model vanished. [], null and an absent key all fall through to the
  # whole line, where each top-level key occurs once.
  seg = $0
  p = index($0, "\"iterations\":[{")
  if (p > 0) { seg = substr($0, p); q = index(seg, "]"); if (q > 0) seg = substr(seg, 1, q) }

  in_tok = sumf(seg, "input_tokens")
  cr = sumf(seg, "cache_read_input_tokens")
  cw5m = sumf(seg, "ephemeral_5m_input_tokens")
  cw1h = sumf(seg, "ephemeral_1h_input_tokens")
  if (cw5m == 0 && cw1h == 0) cw1h = sumf(seg, "cache_creation_input_tokens")

  # web/fetch counts live in top-level server_tool_use, serialized BEFORE iterations,
  # so whole-line first-match stays correct. On multi-iteration lines the top-level
  # count may itself cover one iteration (unverified) — accepted minor undercount.
  web = 0; fetch = 0
  if (match($0, /"web_search_requests":[0-9]+/))
    { f = substr($0, RSTART, RLENGTH); sub(/"web_search_requests":/, "", f); web = f+0 }
  if (match($0, /"web_fetch_requests":[0-9]+/))
    { f = substr($0, RSTART, RLENGTH); sub(/"web_fetch_requests":/, "", f); fetch = f+0 }

  # output_tokens already includes thinking (output_tokens_details.thinking_tokens is a
  # breakdown, not an addend — API semantics), so it is never summed separately.
  out = sumf(seg, "output_tokens")

  # One API message = one count. Claude Code writes one line per content block (thinking,
  # text, each tool_use), all sharing message.id; streaming checkpoints repeat the same
  # input/cache usage while output_tokens grows (2.1.290 sub-agents: 5, 5, 601). Keyed on
  # message.id the LAST line wins — it carries the final output count. message.id is
  # serialized before content, so the first "id":"msg_ is the right one (ids inside
  # content are JSON-escaped and cannot match).
  mid = ""
  if (match($0, /"id":"msg_[^"]*"/)) {
    mid = substr($0, RSTART + 6, RLENGTH - 7)
    mid_model[mid] = model; mid_in[mid] = in_tok; mid_cr[mid] = cr
    mid_cw5m[mid] = cw5m; mid_cw1h[mid] = cw1h; mid_out[mid] = out
    mid_web[mid] = web; mid_fetch[mid] = fetch
    mid_main[mid] = is_main; mid_file[mid] = FILENAME
    next
  }

  # Lines without message.id (older transcripts, hand-written fixtures): fall back to the
  # consecutive-fingerprint rule — the same response re-logged with an identical
  # (model, input_tokens, output_tokens) is a checkpoint; count only the first.
  fingerprint = model ":" in_tok ":" out
  if (fingerprint == prev_fingerprint) next
  prev_fingerprint = fingerprint
  add(model, is_main, FILENAME, in_tok, cr, cw5m, cw1h, out, web, fetch)
}
END {
  for (mid in mid_model)
    add(mid_model[mid], mid_main[mid], mid_file[mid], mid_in[mid], mid_cr[mid],
        mid_cw5m[mid], mid_cw1h[mid], mid_out[mid], mid_web[mid], mid_fetch[mid])
  for (k in agent_seen) { split(k, kp, SUBSEP); a_cnt[kp[1]]++ }
  # Columns 2-8 main, 9-15 sub-agents, 16 distinct agent files that used the model.
  for (m in seen_model)
    print m, in_sum[m]+0, cr_sum[m]+0, cw5m_sum[m]+0, cw1h_sum[m]+0, out_sum[m]+0, \
      web_sum[m]+0, fetch_sum[m]+0, a_in[m]+0, a_cr[m]+0, a_cw5m[m]+0, a_cw1h[m]+0, \
      a_out[m]+0, a_web[m]+0, a_fetch[m]+0, a_cnt[m]+0
}
# <<< SIGMA_AWK
' "${jsonl_files[@]}" > "$_mb_tmp" 2>/dev/null \
          && touch -r "${_mb_tmp}.s" "$_mb_tmp" 2>/dev/null \
          && mv "$_mb_tmp" "$MODEL_BREAKDOWN" 2>/dev/null
        rm -f "${_mb_tmp}.s" "$_mb_tmp" 2>/dev/null ) >/dev/null 2>&1 &
    fi
  fi
  echo "$now" > "$MB_PROBE" 2>/dev/null
}

_turn=0
if [ "$tok_out" -gt 0 ] && [ "$tok_out" != "$prev_tout" ]; then
  _turn=1
  prev_ts=$now
  mb_regen_check
  [ -x "${HOME}/.claude/refresh-pricing.sh" ] && "${HOME}/.claude/refresh-pricing.sh" >/dev/null 2>&1 &

  # Snapshot per-model display values at the time of this turn.
  # Written as cols 5-7 in cache_log so the per-model read below returns the
  # correct values for each model even after a model switch with no intervening call.
  cached_now=$((tok_cr + tok_cw))
  turn_ctx_pct=${ctx_pct:-0}
  turn_ctx_kb=${ctx_kb:-0}

  # Record this turn's 5m/1h cache writes in cache_log for alive-cache TTL tracking.
  # Format per line: "<unix_ts> <cw5m> <cw1h> <model_tag> <cached_now> <ctx_pct> <ctx_kb>". Entries older than 1h are pruned.
  # Each model (Opus, Sonnet, etc.) has a separate cache at Anthropic; entries are tagged
  # with the family prefix ($_cache_filter, derived from the live stdin above) so the
  # read-back filter matches them by construction. The 5m/1h split is read from the newest
  # transcript line OF THIS FAMILY: scoping by model keeps a foreign trailing line
  # (sidechains, compaction summaries, pre-switch turns of another model) from feeding
  # another model's tier into this one. tail -c bounds the scan — this gate fires several
  # times per streaming turn and transcripts reach hundreds of MB, while the line we want
  # only ever sits at the tail. A first-ever turn of a freshly switched model may find no
  # line yet (transcript appends lag stdin) — it extracts 0/0, which the tier inheritance
  # in the prune-and-append below converts to the previous entry's tier.
  # grep -a: transcripts can contain NUL crash-padding; without it GNU grep flips to
  # binary mode at the first NUL and suppresses every later match, so this chain silently
  # returned lines from BEFORE the padding block — weeks-stale tier values (see the
  # compact_boundary grep above for the same failure).
  turn_cw5m=0; turn_cw1h=0
  if [ -n "$transcript_path" ] && [ -f "$transcript_path" ]; then
    _last=$(tail -c 8388608 "$transcript_path" 2>/dev/null | grep -a '"role":"assistant"' \
      | grep -a '"usage"' | grep -aF "\"model\":\"${_cache_filter}" | tail -1)
    if [ -n "$_last" ]; then
      # Sum the ephemeral fields across the iterations[] segment when present: the
      # top-level copy covers only ONE iteration and can read 0/0 when a later
      # iteration wrote the cache — which would flip the ttl display to the 5m tier
      # against a live 1h cache. Same segment rule as the Σ awk above, including the
      # non-empty-array match: 2.1.28x+ "iterations":[] must read the top level.
      _v=$(printf '%s\n' "$_last" | awk '{
        seg = $0
        p = index($0, "\"iterations\":[{")
        if (p > 0) { seg = substr($0, p); q = index(seg, "]"); if (q > 0) seg = substr(seg, 1, q) }
        c5 = 0; t = seg
        while (match(t, /"ephemeral_5m_input_tokens":[0-9]+/)) {
          f = substr(t, RSTART, RLENGTH); sub(".*:", "", f); c5 += f + 0
          t = substr(t, RSTART + RLENGTH)
        }
        c1 = 0; t = seg
        while (match(t, /"ephemeral_1h_input_tokens":[0-9]+/)) {
          f = substr(t, RSTART, RLENGTH); sub(".*:", "", f); c1 += f + 0
          t = substr(t, RSTART + RLENGTH)
        }
        print c5, c1
      }')
      turn_cw5m=${_v%% *}; turn_cw5m=${turn_cw5m:-0}
      turn_cw1h=${_v##* }; turn_cw1h=${turn_cw1h:-0}
    fi
  fi
  _inh_ts=0; _inh5=0; _inh1=0
  {
    while IFS=' ' read -r _ts _5 _1 _m _c _cp _ck; do
      # Carry forward only well-formed entries within the last hour. Dropping malformed lines
      # here purges any poison a garbled parser wrote, so the corruption can't persist past the
      # next turn. Every numeric column must be a plain integer (a multi-token _ck — extra
      # trailing fields from a corrupt line — contains a space and fails this), the model tag
      # must be present, and ctx must be in range.
      [ -z "$_m" ] && continue
      _bad=0
      for _v in "$_ts" "$_5" "$_1" "$_c" "$_cp" "$_ck"; do
        case "$_v" in ''|*[!0-9]*) _bad=1; break ;; esac
      done
      [ "$_bad" = 1 ] && continue
      { [ "$_cp" -le 100 ] && [ "$_ck" -le 100000 ]; } || continue
      [ "$((_ts + 3600 - now))" -gt 0 ] || continue
      echo "$_ts $_5 $_1 $_m $_c $_cp $_ck"
      # Track the newest live same-family tier values for the inheritance below.
      # Compact-floor guard: a pre-compact entry describes a cache that /compact
      # invalidated — inheriting its 1h flag would resurrect a dead cache.
      case "$_m" in
        "${_cache_filter}"*)
          if [ "$_ts" -ge "$compact_floor_ts" ] && [ "$_ts" -gt "$_inh_ts" ]; then
            _inh_ts=$_ts; _inh5=$_5; _inh1=$_1
          fi ;;
      esac
    done < "${TURN_DIR}/cache_log.txt" 2>/dev/null
    # Whiff inheritance: 0/0 extraction means either the family grep found no fresh
    # line (flush race, first turn after a model switch) or the turn wrote nothing new
    # (pure cache-hit turn). Either way the previous cache still exists and reads
    # refresh its TTL server-side — keep the previous tier instead of letting the
    # reader flip the display to the 5m default against a live 1h cache.
    if [ "${turn_cw5m:-0}" -eq 0 ] && [ "${turn_cw1h:-0}" -eq 0 ] && [ "$_inh_ts" -gt 0 ]; then
      turn_cw5m=$_inh5; turn_cw1h=$_inh1
    fi
    echo "${now} ${turn_cw5m} ${turn_cw1h} ${_cache_filter} ${cached_now} ${turn_ctx_pct} ${turn_ctx_kb}"
  } > "${TURN_DIR}/cache_log.txt.tmp" 2>/dev/null && \
    mv "${TURN_DIR}/cache_log.txt.tmp" "${TURN_DIR}/cache_log.txt" 2>/dev/null

  # Commit the turn marker LAST — and atomically. The marker is what closes this gate
  # (tok_out == prev_tout on the next render), so it must land only after cache_log is
  # committed: statusline renders can be killed mid-run (huge-session renders get culled
  # by the harness), and a marker committed first records the turn as done while its
  # cache_log entry is lost — the gate never refires for that turn and the ttl display
  # freezes at expired(0). Marker-last turns a killed render into a plain retry.
  echo "${tok_out}:${now}:${_cc_now}" > "${LAST_STATE}.tmp" 2>/dev/null && \
    mv "${LAST_STATE}.tmp" "$LAST_STATE" 2>/dev/null   # col 3 = harness cost at this turn (compact baseline)
fi

# Idle-render Σ probe: catch background fleet growth between turns. Runs the same
# decide-and-spawn at most every 45s, keyed on the probe file's mtime — NOT breakdown
# age, which stops advancing during genuine quiet and would degenerate into a find(1)
# over thousands of subagent files on every 1s render. touch BEFORE probing so a killed
# render can't retry-storm. This path never writes LAST_STATE or cache_log, so the
# crash-safe marker-last ordering above is unaffected.
if [ "$tok_out" = "$prev_tout" ] && [ -n "$transcript_path" ] && [ -f "$transcript_path" ]; then
  _pb_m=""
  [ -f "$MB_PROBE" ] && IFS= read -r _pb_m < "$MB_PROBE"
  case "$_pb_m" in
    ''|*[!0-9]*) _pb_m=$(stat -c '%Y' "$MB_PROBE" 2>/dev/null || stat -f '%m' "$MB_PROBE" 2>/dev/null) ;;
  esac
  if [ -z "$_pb_m" ] || [ "$((now - _pb_m))" -ge 45 ]; then
    echo "$now" > "$MB_PROBE" 2>/dev/null
    mb_regen_check
    _tick_until "$((now + 45))"
  else
    _tick_until "$((_pb_m + 45))"
  fi
fi

# Find the most recent cache_log entry for the active model, filtered by $_cache_filter —
# derived from the live stdin above the turn gate, the same value used to tag entries on
# write, so tag and filter agree by construction (older entries with full-id tags still
# match: the filter is a prefix of them).
# Used for (a) per-model TTL timer base and (b) which TTL tier the last write used.
model_last_ts=0; model_last_is_1h=0; model_last_cached=0
model_last_ctx_pct=""; model_last_ctx_kb=""
if [ -f "${TURN_DIR}/cache_log.txt" ]; then
  while IFS=' ' read -r _ts _5 _1 _m _c _cp _ck; do
    # Skip entries from a different model; skip old 3-column entries (no model tag)
    [ -z "$_m" ] && continue
    # Reject corrupt entries. A garbled parser (e.g. an old statusline.sh meeting a newer
    # stdin schema) can write a bogus huge value here; without this guard such an entry would
    # win the "most recent" test below and wedge the ctx display indefinitely — clearing /tmp
    # was the only recovery. _ts must be a plain integer and not implausibly far in the future.
    case "$_ts" in ''|*[!0-9]*) continue ;; esac
    # A future entry starts counting at _ts - 300: the tick cache must expire by then.
    [ "$_ts" -gt "$((now + 300))" ] && { _tick_until "$((_ts - 300))"; continue; }
    # Skip entries that predate the last /compact — that cache no longer exists at Anthropic
    [ "$_ts" -lt "$compact_floor_ts" ] && continue
    case "$_m" in
      "${_cache_filter}"*) ;;
      *) continue ;;
    esac
    [ "$_ts" -le "$model_last_ts" ] && continue
    model_last_ts=$_ts
    case "$_1" in ''|*[!0-9]*) model_last_is_1h=0 ;; *) [ "$_1" -gt 0 ] && model_last_is_1h=1 || model_last_is_1h=0 ;; esac
    case "$_c" in ''|*[!0-9]*) model_last_cached=0 ;; *) model_last_cached=$_c ;; esac
    # Adopt stored ctx only when sane: pct in 0..100, kb a plain int within a generous bound.
    # Otherwise leave them empty so the override below is skipped and ctx keeps the freshly
    # parsed stdin value — corrupt state can never clobber a correct live read.
    model_last_ctx_pct=""; model_last_ctx_kb=""
    case "$_cp" in ''|*[!0-9]*) ;; *) [ "$_cp" -le 100 ]    && model_last_ctx_pct=$_cp ;; esac
    case "$_ck" in ''|*[!0-9]*) ;; *) [ "$_ck" -le 100000 ] && model_last_ctx_kb=$_ck ;; esac
  done < "${TURN_DIR}/cache_log.txt"
fi

# Per-model ctx override: use cache_log stored ctx values so switching models in
# opusplan reflects each model's own context immediately without waiting for a new API call.
# Skip when stored ctx_pct=0 — compact or fresh state where the first-pass post-compact
# recovery already produced the correct ctx_str; don't clobber it.
# An entry with the live percentage and cached size is the call stdin describes: keep the live
# window, since entries logged before it was derived hold the full model size.
if [ -n "$model_last_ctx_pct" ] && [ "$model_last_ctx_pct" != "0" ] && [ -n "$model_last_ctx_kb" ]; then
  [ "$model_last_ctx_pct" = "$ctx_pct" ] && [ "$model_last_cached" = "$((tok_cr + tok_cw))" ] \
    && model_last_ctx_kb=$ctx_kb
  ctx_pct=$model_last_ctx_pct
  ctx_kb=$model_last_ctx_kb
  if [ "$ctx_pct" -lt 50 ]; then ctx_color=$GREEN
  elif [ "$ctx_pct" -lt 80 ]; then ctx_color=$YELLOW
  else ctx_color=$RED; fi
  ctx_str="ctx ${ctx_color}${ctx_pct}%${RESET}${DIM}/${ctx_kb}k${RESET}"
fi

# Per-model TTL: base the countdown on the last cache_log entry for the active model so
# switching models shows the correct elapsed time for that model's cache, not a global one.
# Falls back to prev_ts (most recent overall API call) when the model has no log entries yet.
ttl_base_ts=$model_last_ts
[ "$ttl_base_ts" -eq 0 ] && ttl_base_ts=$prev_ts
# For the tick cache: N = the base is this render's clock (no marker, no entry), so the
# countdown never moves; anything but a plain integer is not cached.
_tick_base=$ttl_base_ts
[ "$model_last_ts" -eq 0 ] && [ "$_ls_exists" = 0 ] && _tick_base=N

# TTL countdown: the 1h tier when the most recent cache write used it (common in Claude
# Code), else the 5m tier, so the timer reflects the actual expiry of the cached context.
elapsed=$((now - ttl_base_ts))
_ttl_fmt "$elapsed" "$model_last_is_1h"
fmt_tok_v "$model_last_cached"
_ttl_tail="(${_ft})${RESET}"

# Top-line cost: harness total_cost_usd first, local transcript sum second. The harness
# counter includes sub-agent calls as they land (measured on CC 2.1.290: each agent call
# stepped the total by exactly its priced cost) plus internal calls no transcript records
# (web search runs on Haiku). Since CC 2.1.246 it is persisted as a cost-state line at
# process exit and restored on resume; it still resets on /clear and whenever a run fails
# to restore it. The local sum spans the whole transcript history (parent + sub-agents)
# at LiteLLM rates and may lag a running fleet by up to the idle-probe interval + scan
# time. On 2.1.29x the two should be close; what separates them is internal calls, a
# reset counter, /compact (harness only) and pricing-table drift. Neither figure is the
# authoritative Anthropic bill.
# local_cost_val, have_harness/have_local and the fmt_c texts come from the one awk above.
if [ $have_harness -eq 1 ] && [ $have_local -eq 1 ]; then
  cost_display="${YELLOW}${_fc_cost}${RESET}${DIM} / ${RESET}${YELLOW}${_fc_local}${RESET}"
elif [ $have_harness -eq 1 ]; then
  cost_display="${YELLOW}${_fc_cost}${RESET}"
elif [ $have_local -eq 1 ]; then
  cost_display="${YELLOW}${_fc_local}${RESET}"
else
  cost_display="${DIM}\$0.00${RESET}"
fi

sep="${DIM} │ ${RESET}"

# Line 1: current turn. The output is assembled as prefix + countdown + suffix, the split
# the tick cache stores.
effort_str=""
[ -n "$effort" ] && effort_str="${DIM} (${effort})${RESET}"
printf -v _o1 "%s%s%s%s%s" \
  "${BOLD}${CYAN}${model}${RESET}" "$effort_str" "${sep}" \
  "${ctx_str}" "${sep}"
printf -v _o2 "%s%s" "$cost_display" "${sep}"
fmt_tok_v "$tok_fresh"; _t1=$_ft; fmt_tok_v "$tok_cr"; _t2=$_ft
fmt_tok_v "$tok_cw"; _t3=$_ft; fmt_tok_v "$tok_out"; _t4=$_ft
printf -v _o3 "↑${WHITE}%s${RESET} ${GREEN}+%sr${RESET} ${YELLOW}+%sw${RESET} ↓${BLUE}%s${RESET}" \
  "$_t1" "$_t2" "$_t3" "$_t4"
printf -v _o4 "%s hit ${hit_color}%s%%${RESET}" "${sep}" "$cache_pct"
_out_pre="${_o1}${_o2}${_o3}${_o4}${sep} ~ttl "
_out_post="${_ttl_tail}"$'\n'
_sigma_rerendered=0

# NOTE: Σ rows are computed from transcript JSONLs (parent + subagents), so each row can
# split main vs sub-agent spend. /usage shows the harness ledger instead: per process and
# unattributed, with internal calls the transcripts never see.
# See README "Why the two cost figures differ".
# Lines 2+: per-model totals — read directly from flat-text breakdown (no jq needed)
# Columns: model, main in cr cw5m cw1h out web fetch, agent in cr cw5m cw1h out web fetch, agents
total_cost=0
SIGMA_TXT="${STATE_DIR}/sigma_render.txt"
SIGMA_KEY="${STATE_DIR}/sigma_render.key"
if [ -f "$MODEL_BREAKDOWN" ] && [ -s "$MODEL_BREAKDOWN" ]; then
  # The Σ rows depend only on model_breakdown.txt (rewritten per-turn) and the pricing file
  # (refreshed at most daily) — yet this loop reran every 1s render, re-deriving pricing and
  # formatting per model. Cache the rendered rows keyed on both files' mtimes; on idle renders
  # reuse the cache. total_cost is persisted in SESSION_COST, which the top-line reads directly,
  # so a cache hit needn't recompute it. stat() the mtime BEFORE reading the file so a concurrent
  # background rewrite can only cause an extra recompute, never a stale row cached under a new key.
  _mb_m=$(stat -c '%Y' "$MODEL_BREAKDOWN" 2>/dev/null || stat -f '%m' "$MODEL_BREAKDOWN" 2>/dev/null)
  _pr_m=$(stat -c '%Y' "$PRICING_CACHE" 2>/dev/null || stat -f '%m' "$PRICING_CACHE" 2>/dev/null)
  _sigma_key="${_mb_m:-0}:${_pr_m:-0}"
  _sk=""; [ -f "$SIGMA_KEY" ] && { IFS= read -r -d '' _sk < "$SIGMA_KEY" || :; }
  while :; do case "$_sk" in *$'\n') _sk=${_sk%$'\n'} ;; *) break ;; esac; done   # $(cat) semantics
  if [ -f "$SIGMA_TXT" ] && [ "$_sk" = "$_sigma_key" ]; then
    _sig=""; IFS= read -r -d '' _sig < "$SIGMA_TXT" || :   # every byte, as cat printed it
    _out_post="${_out_post}${_sig}"
  else
    _sigma_rerendered=1   # SESSION_COST changes below, after the top line read it
    _sigma_out=""
    # Columns 2-8 main conversation, 9-15 sub-agents, 16 distinct agent files. An 8-column
    # file from the previous script (kept in /tmp until the next regen) mixes both origins
    # in 2-8: its agent fields read empty, so it renders totals with no attribution suffix.
    while IFS=' ' read -r m_id m_in m_cr m_cw5m m_cw1h m_out m_web m_fetch \
        a_in a_cr a_cw5m a_cw1h a_out a_web a_fetch a_cnt; do
      m_web="${m_web:-0}"; m_fetch="${m_fetch:-0}"
      _legacy=0; [ -z "$a_cnt" ] && _legacy=1
      a_in="${a_in:-0}"; a_cr="${a_cr:-0}"; a_cw5m="${a_cw5m:-0}"; a_cw1h="${a_cw1h:-0}"
      a_out="${a_out:-0}"; a_web="${a_web:-0}"; a_fetch="${a_fetch:-0}"; a_cnt="${a_cnt:-0}"
      _m_tok=$((m_in + m_cr + m_cw5m + m_cw1h + m_out))
      _a_tok=$((a_in + a_cr + a_cw5m + a_cw1h + a_out))
      [ "$((_m_tok + _a_tok))" -eq 0 ] && continue
      m_name=$(model_display "$m_id")
      read m_pin m_pout m_pcr m_pcw5 m_pcw1 <<< "$(pricing_for "$m_id")"
      # One awk prices both origins with the five per-model rates (USD per Mtok).
      read m_cost_main m_cost_agent <<< "$(echo "$m_pin $m_pout $m_pcr $m_pcw5 $m_pcw1 $m_in $m_cr $m_cw5m $m_cw1h $m_out $m_web $m_fetch $a_in $a_cr $a_cw5m $a_cw1h $a_out $a_web $a_fetch" | awk '
        # Web search: $10 per 1k requests. Web fetch has no per-request fee (its content is
        # billed as input tokens), so wf is carried in the breakdown but never priced.
        function c(i, r, w5, w1, o, ws, wf) {
          return (i*$1 + r*$3 + w5*$4 + w1*$5 + o*$2) / 1000000 + ws * 0.010
        }
        { printf "%.6f %.6f", c($6,$7,$8,$9,$10,$11,$12), c($13,$14,$15,$16,$17,$18,$19) }')"
      m_cost=$(awk -v a="$m_cost_main" -v b="$m_cost_agent" 'BEGIN {printf "%.6f", a+b}')
      total_cost=$(awk -v a="$total_cost" -v b="$m_cost" 'BEGIN {printf "%.6f", a+b}')
      m_web=$((m_web + a_web))
      ws_suffix=""
      [ "$m_web" -gt 0 ] 2>/dev/null && ws_suffix=" ${DIM}+${m_web}ws${RESET}"
      who_suffix=""
      if [ "$_legacy" = 0 ]; then
        if [ "$_a_tok" -eq 0 ]; then
          who_suffix=" ${DIM}(main)${RESET}"
        elif [ "$_m_tok" -eq 0 ]; then
          who_suffix=" ${DIM}(agents ×${a_cnt})${RESET}"
        else
          who_suffix=" ${DIM}(main $(fmt_c "$m_cost_main") · agents ×${a_cnt} $(fmt_c "$m_cost_agent"))${RESET}"
        fi
      fi
      _sigma_out="${_sigma_out}$(printf "${DIM}Σ ${CYAN}%s${RESET}${DIM}: ↑%s +%sr +%sw ↓%s = ${YELLOW}%s${RESET}%s%s" \
        "$m_name" \
        "$(fmt_tok $((m_in + a_in)))" "$(fmt_tok $((m_cr + a_cr)))" \
        "$(fmt_tok $((m_cw5m + m_cw1h + a_cw5m + a_cw1h)))" "$(fmt_tok $((m_out + a_out)))" \
        "$(fmt_c $m_cost)" "$ws_suffix" "$who_suffix")"$'\n'
    done < "$MODEL_BREAKDOWN"
    _out_post="${_out_post}${_sigma_out}"
    printf '%s' "$_sigma_out" > "${SIGMA_TXT}.tmp" 2>/dev/null && mv "${SIGMA_TXT}.tmp" "$SIGMA_TXT" 2>/dev/null
    echo "$_sigma_key" > "${SIGMA_KEY}.tmp" 2>/dev/null && mv "${SIGMA_KEY}.tmp" "$SIGMA_KEY" 2>/dev/null
    # Write local sum as fallback for when harness omits cost.total_cost_usd
    echo "$total_cost" > "$SESSION_COST"
  fi
fi

# Σ /compact line: cumulative cost of /compact summarizations this session.
# Exact, not estimated — each value is the harness total_cost_usd delta captured
# at the compact boundary (see the /compact cost capture above). Shown only once a
# compaction has occurred while this feature was active.
if [ "${compact_count:-0}" -gt 0 ]; then
  printf -v _oc "${DIM}Σ ${CYAN}/compact${RESET}${DIM} ×%s: ${YELLOW}%s${RESET}\n" \
    "$compact_count" "$_fc_compact"
  _out_post="${_out_post}${_oc}"
fi

printf '%s%s%s%s' "$_out_pre" "$_ttl_color" "$_ttl_timer" "$_out_post"

# Tick cache write, after the output is out. Only a render whose repeat would print the same
# bytes apart from the countdown: no turn, no /compact capture, no Σ regen started, no Σ
# re-render (it rewrote SESSION_COST after the top line read it), a countdown base the hit
# path can use, and every input strictly older than the start marker (a write by anyone
# during this render, this render's own compact_cost.txt update included, means no cache;
# the next render caches). The marker glob rm also sweeps markers of killed renders, and
# of live ones, whose check then fails: never a wrong cache, at worst none.
_tick_write() {
  local f="${STATE_DIR}/tick.cache" tmp d deps="" n=0 g
  [ -n "$_tick_m" ] && [ -f "$_tick_m" ] || return 0
  [ "$_turn" = 0 ] && [ "$_cc_captured" = 0 ] && [ "$_mb_spawned" = 0 ] \
    && [ "$_sigma_rerendered" = 0 ] || return 0
  case "$_tick_base" in N) ;; ''|*[!0-9]*) return 0 ;; esac
  case "$model_last_is_1h" in 0|1) ;; *) return 0 ;; esac
  _tick_mask || return 0
  _tick_cfg
  case "$_tcfg" in *$'\n'*) return 0 ;; esac
  for d in "$transcript_path" "$MODEL_BREAKDOWN" "$PRICING_CACHE" "$SESSION_COST" "$LAST_STATE" \
      "${TURN_DIR}/cache_log.txt" "$COMPACT_STATE" "$SIGMA_TXT" "$SIGMA_KEY" "${BASH_SOURCE[0]}"; do
    [ -n "$d" ] || continue
    case "$d" in *$'\n'*) return 0 ;; esac
    if [ -f "$d" ]; then
      [ "$_tick_m" -nt "$d" ] || return 0
      deps="${deps}f${d}"$'\n'
    else
      deps="${deps}-${d}"$'\n'
    fi
    n=$((n + 1))
  done
  tmp="${f}.tmp.new.$$"
  printf 'tick1 %s %s %s %s %s %s\n%s\n%s%s%s%s' "$_tick_vu" "$_tick_base" "$model_last_is_1h" \
    "${#_out_pre}" "${#_out_post}" "$n" "$_tcfg" "$deps" "$_out_pre" "$_out_post" "$_tkey" \
    > "$tmp" 2>/dev/null || return 0
  # Re-check after the write: an input written between the loop above and now is newer
  # than the marker; a regen started since would land backdated.
  for d in "$transcript_path" "$MODEL_BREAKDOWN" "$PRICING_CACHE" "$SESSION_COST" "$LAST_STATE" \
      "${TURN_DIR}/cache_log.txt" "$COMPACT_STATE" "$SIGMA_TXT" "$SIGMA_KEY"; do
    [ -n "$d" ] && [ -f "$d" ] && { [ "$_tick_m" -nt "$d" ] || return 0; }
  done
  for g in "${MODEL_BREAKDOWN}".tmp*; do [ -e "$g" ] && return 0; done
  mv -f "$tmp" "$f" 2>/dev/null
}
if [ -n "$_tick_m" ]; then
  _tick_write
  rm -f "${STATE_DIR}"/tick.cache.tmp.* 2>/dev/null
fi
