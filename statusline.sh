#!/bin/bash
#
# claude-code-statusline v1.0.0
#
# A custom statusline for Claude Code (Anthropic's CLI) that surfaces:
#   • working directory and current git branch (or short SHA on detached HEAD)
#   • current model
#   • OAuth subscription limits — time-to-reset, 5h and 7d utilization
#   • session cost with 4-tier color gradient
#   • context window usage (raw tokens + percentage)
#
# Flow: preflight → parse JSON → fetch (cached) OAuth → format each value
# → assemble conditional segments[] → join with SEP_OUT → emit.
#
# Tunables live in one block below. Visual-hierarchy rationale (DIM auxiliary,
# utilization gradient, cost-as-signal) is documented in README.md.
#
# Platform:     macOS today (full support); Linux/Windows ready — only the
#               two `os_*` shim functions below need a token-source impl
# Bash:         3.2+ (works with /bin/bash on macOS)
# Dependencies: jq, curl, awk, python3 (+ `security` on macOS for Keychain)
# Honors:       $NO_COLOR (https://no-color.org), $STATUSLINE_OS for override
# Cache:        ${XDG_CACHE_HOME:-$HOME/.cache}/claude-code-statusline/
# Quality:      shellcheck-clean, runs under `set -euo pipefail`
# License:      MIT
#

set -euo pipefail

# ─── OS detection ──────────────────────────────────────────────────────────
# Drives both the dependency preflight (security only on macOS) and the
# os_* shim functions below. Override with STATUSLINE_OS=linux for testing.
# BSDs and Solaris fall through to "unknown" today; if you add a branch for
# them, note that BSD `stat` uses `-f %m` like macOS (share os_cache_mtime).
case "${STATUSLINE_OS:-${OSTYPE:-}}" in
    macos|darwin*)               STATUSLINE_OS="macos"   ;;
    linux*)                      STATUSLINE_OS="linux"   ;;
    msys*|cygwin*|mingw*|windows) STATUSLINE_OS="windows" ;;
    *)                           STATUSLINE_OS="unknown" ;;
esac

# ─── Dependency preflight ──────────────────────────────────────────────────
# If a required dep is missing, print the error inline so the user sees it
# in Claude Code's statusline instead of a silently broken render. The list
# is per-OS — `security` is macOS-only.
_required="jq curl awk python3"
[ "$STATUSLINE_OS" = "macos" ] && _required="$_required security"
for _cmd in $_required; do
    if ! command -v "$_cmd" >/dev/null 2>&1; then
        printf 'statusline: missing dependency: %s' "$_cmd"
        exit 0
    fi
done
unset _cmd _required

# ─── OS portability shim ───────────────────────────────────────────────────
# Two functions abstract every OS-specific call. To port to Linux/Windows,
# only these need a real implementation — the rest of the script is platform-
# agnostic. Both must succeed silently (return empty on failure) so that a
# missing token source degrades gracefully into a hidden limits segment.

# os_cache_mtime FILE — print mtime as Unix epoch, empty on failure.
os_cache_mtime() {
    case "$STATUSLINE_OS" in
        macos)         stat -f %m "$1" 2>/dev/null ;;
        linux|windows) stat -c %Y "$1" 2>/dev/null ;;
        *)             return 0 ;;
    esac
}

# os_read_oauth_token — print Claude Code OAuth access token, empty on failure.
os_read_oauth_token() {
    case "$STATUSLINE_OS" in
        macos)
            security find-generic-password -s "Claude Code-credentials" -w 2>/dev/null \
                | python3 -c "import sys,json; print(json.load(sys.stdin)['claudeAiOauth']['accessToken'])" 2>/dev/null
            ;;
        linux)
            # TODO(linux): research where Claude Code Linux stores credentials.
            # Likely candidates to try (in order):
            #   1. ${XDG_CONFIG_HOME:-$HOME/.config}/claude/credentials.json
            #   2. ${XDG_DATA_HOME:-$HOME/.local/share}/claude/...
            #   3. libsecret via `secret-tool lookup service "Claude Code-credentials"`
            return 0
            ;;
        windows)
            # TODO(windows): research where Claude Code Windows stores credentials.
            # Likely candidates to try (in order):
            #   1. Credential Manager via `cmdkey /list:Claude*` (or via PowerShell)
            #   2. %APPDATA%/Claude/credentials.json (Roaming)
            #   3. %LOCALAPPDATA%/Claude/...
            return 0
            ;;
        *)
            return 0
            ;;
    esac
}

# ─── Tunables ──────────────────────────────────────────────────────────────
# All user-facing thresholds live here. Adjust to taste — no other place in
# the script needs editing for these.

# Cost gradient — color shifts at these spend tiers (USD).
COST_TIER_NORMAL=5      # < $5  → green     (typical session)
COST_TIER_NOTABLE=15    # < $15 → yellow    (notable)
COST_TIER_HEAVY=30      # < $30 → red       (heavy)
                        # ≥ $30 → bold red  (extreme)

# Context window — color shifts at these usage percentages.
CONTEXT_WARN_PCT=30     # < 30%       → green
CONTEXT_DANGER_PCT=60   # 30%–60%     → yellow
                        # ≥ 60%       → red

# OAuth subscription limits — color shifts on *utilization* %.
# (0% = untouched, 100% = exhausted.) Matches context direction: higher = worse.
# 0% is always DIM (unconditional, "no signal yet") — set in usage_color()
# itself, not driven by the thresholds below.
USAGE_WARN_PCT=50       # < 50%   → no color (default)
                        # 50%–79% → yellow
USAGE_DANGER_PCT=80     # ≥ 80%   → red

# Network and caching.
CACHE_TTL_SECONDS=120     # OAuth response cache lifetime
CURL_MAX_TIME=3           # Max total time for the OAuth fetch (seconds)
CURL_CONNECT_TIMEOUT=2    # Max time to establish connection (seconds)

# ─── Optional segments ─────────────────────────────────────────────────────
# Set any of these to 0 in your environment to hide that segment without
# editing the script. Disabled segments also skip their underlying work
# (no OAuth fetch, no git lookup) so the statusline gets faster, too.
#
# Example:
#   STATUSLINE_LIMITS=0 bash statusline.sh
SHOW_LIMITS="${STATUSLINE_LIMITS:-1}"   # OAuth 5h/W limits segment
SHOW_GIT="${STATUSLINE_GIT:-1}"         # Git branch in dir segment
SHOW_COST="${STATUSLINE_COST:-1}"       # Session cost segment
SHOW_CONTEXT="${STATUSLINE_CONTEXT:-1}" # Context window segment

# ─── Colors ────────────────────────────────────────────────────────────────
# ANSI-C quoting ($'...') stores the actual ESC byte at assignment time —
# every variable below holds a real escape sequence, usable directly in `%s`.
BLUE=$'\033[34m'
GREEN=$'\033[32m'
YELLOW=$'\033[33m'
RED=$'\033[31m'
CYAN=$'\033[36m'
DIM=$'\033[2m'
BOLD_RED=$'\033[1;31m'
RESET=$'\033[0m'

# Honor NO_COLOR (https://no-color.org). Must run AFTER color defs and
# BEFORE separator construction so the separators inherit the blanked state.
if [ -n "${NO_COLOR:-}" ]; then
    BLUE=''; GREEN=''; YELLOW=''; RED=''
    CYAN=''; DIM=''; BOLD_RED=''; RESET=''
fi

# Separators: two tiers of visual weight, both dimmed so values pop.
# SEP_OUT ( • ) marks top-level segment boundaries.
# SEP_IN  ( · ) marks sub-group boundaries within a segment.
#
# A third visual element — the tight inline `·` glued to a scope label,
# e.g. `${DIM}5h·${RESET}` in the limits block — looks like a separator
# but isn't: it lives inside a DIM block as part of the label prefix.
# No constant for it; it's just a literal character.
#
# Example: in `2h29m · 5h·91% · 7d·55%`, the spaced ` · ` is SEP_IN,
# while the tight `·` between `5h` and `91%` is the inline label glue.
SEP_OUT=" ${DIM}•${RESET} "
SEP_IN=" ${DIM}·${RESET} "

# ─── Read JSON input from Claude Code ──────────────────────────────────────
input=$(cat)

# Single jq call extracts everything we need from the input JSON. Tab-
# separated so values containing spaces (paths, model names) survive
# `read -r` correctly. Defaults via `// 0` and `// "?"` ensure no `null`
# strings leak through to the rest of the script.
#
# Why sum input + cache_creation + cache_read into "current usage": all
# three token types count against the context window in Anthropic's own
# accounting — they're displayed together in the API's usage views.
parsed_input=$(jq -r '
  [
    (.workspace.current_dir              // "."),
    (.model.display_name                 // "?"),
    (.context_window.context_window_size // 0),
    ((.context_window.current_usage.input_tokens               // 0) +
     (.context_window.current_usage.cache_creation_input_tokens // 0) +
     (.context_window.current_usage.cache_read_input_tokens     // 0)),
    (.cost.total_cost_usd                // 0)
  ] | @tsv
' <<<"$input" 2>/dev/null) || parsed_input=$'.\t?\t0\t0\t0'

# `IFS=$'\t'` localizes the split character to `read` only.
IFS=$'\t' read -r current_dir model context_size current_tokens session_cost \
    <<<"$parsed_input" || true

# Fall back to $PWD if jq returned "null", empty, or "." — so basename
# always produces something meaningful.
case "${current_dir:-}" in
    ''|null|'.') current_dir="$PWD" ;;
esac
dir_name="$(basename "$current_dir")"

# awk handles div-by-zero and float math — bash can't compare floats.
context_pct=0
if [ -n "${current_tokens:-}" ] && [ -n "${context_size:-}" ]; then
    context_pct=$(awk -v t="$current_tokens" -v s="$context_size" 'BEGIN {
        if (s+0 > 0) printf "%d", (t*100)/s
        else print "0"
    }' 2>/dev/null) || context_pct=0
fi

# ─── Git branch (only if enabled) ──────────────────────────────────────────
# Short SHA on detached HEAD, empty if not a repo. Subshell isolates `cd`;
# `exit 0` inside `$( ... )` returns empty cleanly without tripping `set -e`.
git_branch=""
if [ "$SHOW_GIT" = "1" ]; then
    git_branch=$(
        cd "$current_dir" 2>/dev/null || exit 0
        git symbolic-ref --short HEAD 2>/dev/null \
            || git rev-parse --short HEAD 2>/dev/null \
            || exit 0
    ) || git_branch=""
fi

# ─── OAuth subscription usage limits (only if enabled) ─────────────────────
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/claude-code-statusline"
USAGE_CACHE_FILE="$CACHE_DIR/usage.json"

fetch_usage() {
    local token
    token=$(os_read_oauth_token) || return 0
    [ -z "$token" ] && return 0

    # --max-time prevents the statusline from hanging on bad networks.
    # Without it, Claude Code freezes for ~120s when wifi is flaky.
    curl -s --max-time "$CURL_MAX_TIME" --connect-timeout "$CURL_CONNECT_TIMEOUT" \
        "https://api.anthropic.com/api/oauth/usage" \
        -H "Authorization: Bearer $token" \
        -H "anthropic-beta: oauth-2025-04-20" \
        -H "Accept: application/json" 2>/dev/null || return 0
}

get_usage() {
    local now cache_time data
    now=$(date +%s)
    cache_time=0
    if [ -f "$USAGE_CACHE_FILE" ]; then
        # Empty fallback covers the `unknown` OS shim path, where the function
        # exits 0 without printing — `$(...)` captures "" rather than failing.
        cache_time=$(os_cache_mtime "$USAGE_CACHE_FILE" 2>/dev/null)
        [ -z "$cache_time" ] && cache_time=0
    fi

    if [ $((now - cache_time)) -gt "$CACHE_TTL_SECONDS" ]; then
        data=$(fetch_usage)
        # Cache only on success — malformed responses don't poison the cache.
        if [ -n "$data" ] && printf '%s' "$data" | jq -e '.five_hour' >/dev/null 2>&1; then
            mkdir -p "$CACHE_DIR" 2>/dev/null && chmod 700 "$CACHE_DIR" 2>/dev/null || true
            ( umask 077; printf '%s' "$data" >"$USAGE_CACHE_FILE" ) 2>/dev/null || true
        fi
    fi

    if [ -f "$USAGE_CACHE_FILE" ]; then
        cat "$USAGE_CACHE_FILE" 2>/dev/null || true
    fi
    return 0
}

usage_color() {
    local val=$1
    # Numeric guard — fallback "?" must not reach integer comparison.
    if ! [[ "$val" =~ ^[0-9]+$ ]]; then
        printf '%s' "$RESET"
        return
    fi
    # Utilization direction: 0% = no signal yet (DIM), higher = worse.
    if   [ "$val" -eq 0 ];                   then printf '%s' "$DIM"
    elif [ "$val" -ge "$USAGE_DANGER_PCT" ]; then printf '%s' "$RED"
    elif [ "$val" -ge "$USAGE_WARN_PCT"   ]; then printf '%s' "$YELLOW"
    else                                          printf '%s' "$RESET"
    fi
}

usage_data=""
five_h_used=""
week_used=""
time_left=""
limits_fmt=""

if [ "$SHOW_LIMITS" = "1" ]; then
    usage_data=$(get_usage)
fi

if [ -n "$usage_data" ]; then
    parsed_usage=$(jq -r '
        [.five_hour.utilization // 0,
         .seven_day.utilization // 0,
         .five_hour.resets_at   // ""] | @tsv
    ' <<<"$usage_data" 2>/dev/null) || parsed_usage=$'0\t0\t'

    IFS=$'\t' read -r five_h_used week_used five_h_reset \
        <<<"$parsed_usage" || true

    # Round floats to integer percent (API may return non-integer utilization).
    five_h_used=$(awk -v u="$five_h_used" 'BEGIN { printf "%d", u }' 2>/dev/null) || five_h_used="?"
    week_used=$(awk  -v u="$week_used"   'BEGIN { printf "%d", u }' 2>/dev/null) || week_used="?"

    # Python is needed for ISO-8601 parsing. The reset string is passed via
    # argv (sys.argv[1]) — never interpolated into the script body — so a
    # malicious or malformed API response cannot inject Python code.
    if [ -n "$five_h_reset" ]; then
        time_left=$(python3 -c '
import sys
from datetime import datetime, timezone
reset = datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00"))
diff = reset - datetime.now(timezone.utc)
hours = int(diff.total_seconds() // 3600)
mins = int((diff.total_seconds() % 3600) // 60)
print(f"{hours}h{mins}m" if hours > 0 else f"{mins}m")
' "$five_h_reset" 2>/dev/null) || time_left=""
    fi
fi

if [ -n "$five_h_used" ] && [ -n "$week_used" ]; then
    five_color=$(usage_color "$five_h_used")
    week_color=$(usage_color "$week_used")

    # Scope label (5h/7d) stays DIM — it's structural, not signal.
    # The percent carries the utilization color.
    five_block="${DIM}5h·${RESET}${five_color}${five_h_used}%${RESET}"
    week_block="${DIM}7d·${RESET}${week_color}${week_used}%${RESET}"

    # Time-to-reset is optional DIM context prefixed to the limits group.
    if [ -n "$time_left" ]; then
        limits_fmt="${DIM}${time_left}${RESET}${SEP_IN}${five_block}${SEP_IN}${week_block}"
    else
        limits_fmt="${five_block}${SEP_IN}${week_block}"
    fi
fi

# ─── Cost ──────────────────────────────────────────────────────────────────
format_cost() {
    local cost="$1"
    if [ "$cost" = "null" ] || [ -z "$cost" ] || [ "$cost" = "0" ]; then
        printf '%s' "\$0.00"
    else
        printf "\$%.2f" "$cost" 2>/dev/null || printf '%s' "\$0.00"
    fi
}

# Color cost by spend tier. Thresholds come from the Tunables block above.
# Turns the dollar amount from decoration into a real signal.
cost_color() {
    local cost="$1" tier
    if [ -z "$cost" ] || [ "$cost" = "null" ]; then
        printf '%s' "$GREEN"
        return
    fi
    tier=$(awk -v c="$cost" \
                -v t1="$COST_TIER_NORMAL" \
                -v t2="$COST_TIER_NOTABLE" \
                -v t3="$COST_TIER_HEAVY" \
                'BEGIN {
        if      (c+0 < t1) print 1
        else if (c+0 < t2) print 2
        else if (c+0 < t3) print 3
        else               print 4
    }' 2>/dev/null) || tier=4
    case "$tier" in
        1) printf '%s' "$GREEN" ;;
        2) printf '%s' "$YELLOW" ;;
        3) printf '%s' "$RED" ;;
        *) printf '%s' "$BOLD_RED" ;;
    esac
}

session_fmt="$(cost_color "$session_cost")$(format_cost "$session_cost")${RESET}"

# ─── Context window display ────────────────────────────────────────────────
format_tokens() {
    local tokens="$1"
    if ! [[ "$tokens" =~ ^[0-9]+$ ]]; then
        printf '0'
        return
    fi
    awk -v t="$tokens" 'BEGIN {
        if      (t >= 1000000) printf "%.1fM", t/1000000
        else if (t >= 1000)    printf "%.0fk", t/1000
        else                   printf "%d", t
    }'
}

context_size_fmt="$(format_tokens "${context_size:-0}")"
current_tokens_fmt="$(format_tokens "${current_tokens:-0}")"

if   [ "$context_pct" -lt "$CONTEXT_WARN_PCT"   ]; then context_color="$GREEN"
elif [ "$context_pct" -lt "$CONTEXT_DANGER_PCT" ]; then context_color="$YELLOW"
else                                                    context_color="$RED"
fi
context_fmt="${context_color}${current_tokens_fmt}/${context_size_fmt} (${context_pct}%)${RESET}"

# ─── Final render ──────────────────────────────────────────────────────────
# Build segments conditionally, then join with SEP_OUT in a single loop.
# Adding/removing segments later is a one-liner — no nested printf branching.
segments=()

# Directory segment, optionally suffixed with the dimmed git branch.
if [ "$SHOW_GIT" = "1" ] && [ -n "$git_branch" ]; then
    segments+=("${BLUE}${dir_name}${RESET} ${DIM}(${git_branch})${RESET}")
else
    segments+=("${BLUE}${dir_name}${RESET}")
fi

# Model — always shown.
segments+=("${CYAN}${model}${RESET}")

if [ "$SHOW_LIMITS" = "1" ] && [ -n "$limits_fmt" ]; then
    segments+=("$limits_fmt")
fi

if [ "$SHOW_COST" = "1" ]; then
    segments+=("$session_fmt")
fi

if [ "$SHOW_CONTEXT" = "1" ]; then
    segments+=("$context_fmt")
fi

out="${segments[0]}"
for ((i = 1; i < ${#segments[@]}; i++)); do
    out="${out}${SEP_OUT}${segments[i]}"
done
printf '%s' "$out"
