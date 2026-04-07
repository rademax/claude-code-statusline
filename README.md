# claude-code-statusline

**A statusline for Claude Code that surfaces what actually matters: subscription limits, session cost, and context window — with deliberate visual hierarchy.**

Most Claude Code statuslines show numbers. This one is designed so the *actionable* numbers pop and the contextual ones recede. Auxiliary info (separators, time-to-reset, branch name) is dimmed; alert signals (limit %, cost, context %) get colored gradients. The result is a single line you can read at a glance.

## Preview

```
my-project (main) • Opus 4.6 • 2h30m · 5h·66% · 7d·35% • $0.42 • 45k/200k (22%)
```

## Features

- **OAuth subscription limits** — 5-hour and 7-day utilization with live time-to-reset, cached 2 minutes
- **Cost gradient** — green/yellow/red/bold-red across four spend tiers
- **Context window** — tokens + percentage with color gradient
- **Git-aware directory** — branch name, or short SHA on detached HEAD
- **Honors `NO_COLOR`** ([no-color.org](https://no-color.org))
- **Fast & robust** — ~120 ms warm cache, `set -euo pipefail`, shellcheck-clean, fails open on bad input

## Quick start

```bash
git clone https://github.com/rademax/claude-code-statusline.git
brew install jq   # only dep not preinstalled on macOS
```

Add to `~/.claude/settings.json` and restart Claude Code:

```json
{
  "statusLine": {
    "type": "command",
    "command": "bash /absolute/path/to/claude-code-statusline/statusline.sh"
  }
}
```

## Requirements

macOS today (Linux/Windows scaffolded — see Limitations). Bash 3.2+, `jq` `curl` `awk` `python3`. Pro/Max subscription for the limits segment (without it the segment is silently hidden, the rest works).

## Configuration

**Hide segments** via env vars (`0` to hide; disabled segments skip their work):

| Variable | Hides |
|---|---|
| `STATUSLINE_LIMITS=0` | `2h30m · 5h·66% · 7d·35%` |
| `STATUSLINE_GIT=0` | `(main)` |
| `STATUSLINE_COST=0` | `$0.42` |
| `STATUSLINE_CONTEXT=0` | `45k/200k (22%)` |

**Tweak thresholds** — all named constants live in one `Tunables` block at the top of `statusline.sh`. Cost tiers, context %, limit %, cache TTL, network timeouts.

## How the OAuth limits work

Reads your token from macOS Keychain (`security find-generic-password -s "Claude Code-credentials"`), calls the **undocumented** `api/oauth/usage` endpoint with `anthropic-beta: oauth-2025-04-20`, parses `five_hour.utilization` / `seven_day.utilization` / `five_hour.resets_at`, caches the response for 2 minutes in `~/.cache/claude-code-statusline/usage.json` (`0600` in a `0700` dir).

The endpoint can break without notice. If it does, the limits segment quietly disappears.

## Design notes

This statusline is opinionated. Three deliberate choices set it apart from "show every number" statuslines:

### 1. Hierarchical separators

Three layers, all dimmed:

- ` • ` between top-level segments
- ` · ` between sub-groups within a segment
- tight `·` inline in `5h·66%` — actually part of the DIM label, not a separator

Your eye parses the limits as a pair (`5h·NN% · 7d·NN%`) with a DIM "when" prefix, not as five loose numbers.

### 2. DIM on auxiliary information

Only the **percentage** is the actionable signal. Time-to-reset, scope labels (`5h`, `7d`), and the git branch are all context — they get DIM. This frees the bright parts to actually mean something.

Special case: at exactly `0%` utilization, even the percentage goes DIM. No signal yet, no color.

### 3. Cost gradient that means something

Most cost displays are green from `$0.01` to `$50.00` — a wasted color channel. Here: `<$5` green, `<$15` yellow, `<$30` red, `≥$30` **bold red**. When it goes yellow, you slow down without doing math.

## Troubleshooting

- **Limits segment missing** — no Pro/Max subscription, or token expired. Re-login in Claude Code.
- **Stale data** — `rm ~/.cache/claude-code-statusline/usage.json` to force-refresh (cache TTL is 2 min).
- **Test without Claude Code** — pipe a fake payload:
  ```bash
  echo '{"cost":{"total_cost_usd":0.42}}' | bash statusline.sh
  ```

## Limitations

- **macOS today; Linux/Windows scaffolded but not finished.** All OS-specific calls are isolated in two `os_*` shim functions at the top of `statusline.sh`. To finish the port, find where Claude Code stores its OAuth credentials on your platform and fill in `os_read_oauth_token`. PRs welcome — TODO blocks list the likely candidates.
- Undocumented `api/oauth/usage` endpoint may break without notice.
- Segment order is fixed (edit the array at the bottom of the script to rearrange).

## Contributing

PRs welcome. Run `shellcheck statusline.sh` (must be clean), test with `NO_COLOR=1`, test the four cost tiers via the troubleshooting JSON above.

## License

[MIT](LICENSE)
