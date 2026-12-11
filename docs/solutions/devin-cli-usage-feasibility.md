---
title: Devin CLI usage works through official auth status and read-only /usage PTY probe
date: 2026-12-08
category: provider-integration
tags: [devin, cli, usage, pty, xdg, account-isolation]
---

# Devin CLI usage feasibility

## Decision

Devin is feasible as an opt-in Headroom subscription provider using only the official `devin`
CLI (`https://docs.devin.ai/cli`). Headroom never reads `~/.local/share/devin/credentials.toml`,
never reads browser cookies, and never calls Cognition's internal RPC endpoints directly.

## Verified build and read path

Verified on 2026-12-07 and 2026-12-08 with official `devin 3000.14.30821 (a09cd7f323ee)` on
macOS (Apple silicon):

1. **ACP inspection:** `devin acp --process-model in-process` responds to `initialize` and
   prewarms `SeatManagementService/GetUserStatus`, but does not expose a requestable billing or
   usage JSON-RPC method (`_cognition.ai/billingInformation` returns `-32601 Method not found`).
2. **Auth preflight (`devin auth status`):** Run non-interactively through `StdioChildProcess`
   with `/dev/null` stdin and stderr discarded.
   - Signed-out output prints `Not logged in.` (exit 0) and short-circuits immediately to
     `.devinSignedOut` without starting the TUI or opening a browser.
   - Signed-in output prints `Logged in (via Devin).`, `Plan:` / `Tier:` (e.g. `Max`), and
     `Email:`, giving plan and weak identity context without touching credential files.
3. **Read-only PTY `/usage` probe (`DevinUsageCLIProbe`):**
   - Spawns `devin --process-model in-process --respect-workspace-trust false` in a `40 × 120`
     PTY inside Headroom's own empty, owner-only `DevinProbe` folder.
   - Answers DSR cursor queries (`ESC [ 6 n` → `ESC [ 1 ; 1 R`) and OSC 11 queries only when
     those bytes appear in the stream.
   - Requires positive allowlist gates before writing:
     1. Ready screen contains both `Devin CLI` and `Ask Devin` (and no signed-out prompt),
        followed by a short settle window.
     2. Typing `/usage` displays the slash-command autocomplete row matching
        `/usage Show session usage`.
     3. One carriage return (`\r`) executes `/usage` and prints the panel (`Usage`, quota
        rows, and `No usage yet in this session.`), completing in ~4.4 s total.
   - Verified in `devin` CLI logs: `/usage` makes one read-only
     `/exa.seat_management_pb.SeatManagementService/GetUserStatus` call and sends zero model
     prompts or tokens.
   - Closes the PTY master descriptor before terminating the child process group (#273), with
     hard deadlines and `ChildProcessReaper` cleanup.

## Quota semantics and window mapping

- **Weekly:** `Weekly ... <N>% used · resets in <countdown>` maps to `WindowKind.weekly` with
  a scheduled reset computed from the reported countdown (`now + duration`).
- **Daily (Free / Pro plans):** `Daily ... <N>% used · resets in <countdown>` maps to
  `WindowKind.billingPeriod(label: "Daily", duration: 86_400)`. Max plans hide the daily cap
  and report only `Weekly`.
- **Extra usage balance:** Parsed as `extraUsageBalanceDollars` for completeness only and kept
  separate from subscription allowance windows (not rendered as a meter).
- **No quota data:** `No quota data available.` (e.g. credit-only Teams/Enterprise setups)
  returns a `.live` snapshot with one `.unavailable` Weekly row rather than faking `0%`.
- **Malformed/unrecognized output:** Fails safe to `.devinFormatChanged` or
  `.devinTransientCapture`, never zero.

## Multi-account isolation

Verified live on `devin 3000.14.30821`:
- Setting `XDG_DATA_HOME`, `XDG_CONFIG_HOME`, `XDG_CACHE_HOME`, and `XDG_STATE_HOME` isolates
  `devin` completely. Running `devin auth status` in a fresh XDG directory prints
  `Not logged in.` pointing at `<XDG_DATA_HOME>/devin/credentials.toml` and does not fall back
  to `~/.local/share/devin/credentials.toml`.
- Every spawn and the Terminal sign-in script share `DevinCLI.environment` /
  `DevinCLI.shellEnvironmentLines`, which strip all inherited `DEVIN_*` and `XDG_*` variables
  before applying the account's own XDG paths (or leaving them unset for the built-in account).
- Sign-in runs `devin auth login` in Terminal (`.exitSignalled` waiting policy); reset runs
  `devin auth logout || true; devin auth login`.

## Live vs. synthetic verification

- **Live-verified on `devin 3000.14.30821` (Devin Max account):**
  - `devin auth status` (built-in signed in and XDG-isolated signed out)
  - PTY `/usage` capture (`Weekly` percentage, `resets in 5d 10h` countdown, `Extra usage
    balance`, `No usage yet in this session.`), confirmed read-only `GetUserStatus` in CLI logs
- **Source-derived / synthetic fixtures (not live-verified on real accounts):**
  - Pro/Free plan `Daily` + `Weekly` two-row layout
  - `No quota data available.` Teams/Enterprise capture
  - Absolute UTC reset timestamp fallback
