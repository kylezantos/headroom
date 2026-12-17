---
title: Devin usage through the official CLI
date: 2026-12-11
category: provider-integration
tags: [devin, cli, usage, pty, xdg, account-isolation]
---

# Devin CLI usage feasibility

## Read boundary

Devin is an opt-in subscription provider. Headroom drives the official `devin` CLI's
[`auth status` and `/usage`](https://docs.devin.ai/cli/reference/commands), never reads
`credentials.toml` or browser cookies, and never calls Cognition's private RPC endpoints.
The contributor's CLI logs showed `/usage` dispatching the read-only
`SeatManagementService/GetUserStatus` call with zero model turns.

The probe first runs `devin auth status --process-model in-process` with `/dev/null` stdin
and discarded stderr. A signed-out result short-circuits before any TUI launch. Signed-in
output supplies `Plan:` / `Tier:` and email; the email becomes a weak identity digest, never
a credential. Unknown output is a typed transient failure, not evidence of sign-out.

The TUI runs `devin --process-model in-process --respect-workspace-trust false` in a 40×120
PTY in Headroom's empty, owner-only `DevinProbe` directory. The trust override applies to
that directory only. In-process mode avoids the shared CLI daemon. Every phase is bounded;
teardown closes the master before terminating/reaping the process group.

Before typing `/usage`, the current screen must contain both `Devin CLI` and `Ask Devin`,
without a login, trust or MCP interruption, including after the boot settle. Before the
single carriage return, exactly one slash-command row must have the captured selected marker
`│`, the command token `/usage` on background `48;5;234`, and `Show session usage`.
A settle (0.6 s of no new paint, 1.5 s at most) and then one last non-blocking read
recheck selection and interruptions on the newest screen. The settle was 150 ms until
2026-12-16, when a CI runner showed it was too short: a repaint 50 ms later in the test fake
arrived after it, and Enter went. Each terminal query gets one reply only; a query left in
the previous read's tail is never answered a second time. A bounded terminal-cell reducer applies
incremental cursor moves, erasures and styling; old erased rows cannot authorize input.
Incomplete synchronized frames and unsupported display operations refuse input.
Unknown screens return `.devinUnknownUI`; they are not automatically opened in Terminal.

## Current CLI compatibility

Maintainer evidence on **2026-12-11, `devin 3000.17.16 (fd34b432f577)`, Apple silicon, Free**:
the contributor's two-query probe did not paint. The CLI needs requested-only replies to
OSC 10 (white foreground), OSC 11 (black background), DSR (1;1), kitty keyboard flags (0),
and DA1 (`?62;22c`). Both BEL and ST OSC terminators are handled across read boundaries.
Even with those replies, the first frame stayed empty until a resize. The probe makes one
bounded 41×121 then 40×120 resize/SIGWINCH nudge after boot negotiation.

The merged Swift `--probe-devin` also succeeded on this version: Free plan, Daily and
Weekly both 100% remaining. The first Swift runs exposed partial-erase handling and an
inherited `NO_COLOR=1`; the fixed probe pins `TERM=xterm-256color`, clears `NO_COLOR`, and
sets `FORCE_COLOR=2` so the captured selected-row style remains available. The original
compatibility finding and ten-poll inventory used a faithful Python PTY harness, a distinct
evidence source from the successful merged Swift read.

## Quota and reset semantics

- Weekly maps to `.weekly`. Daily maps to `.billingPeriod(label: "Daily", duration: 86_400)`;
  it is not a five-hour window. The current Free account live-verified both rows: Daily 0%
  used, reset in 14h 39m; Weekly 0% used, reset in 1d 14h. The footer's 100% remaining agreed.
- The contributor's Max account exposed Weekly only. Free's two-row shape is live evidence;
  the Pro fixture's specific plan and percentages remain synthetic.
- Extra usage balance is parsed separately and has no API-spend row or percentage meter:
  a prepaid balance is a different quantity from subscription quota.
- `No quota data available.` yields a live snapshot with an unavailable Weekly row, never
  an invented zero. This Teams/Enterprise shape remains source-derived/synthetic.
- Relative resets are initially estimated as capture time plus countdown. Continuity holds
  the previous deadline when the new estimate is within one hour, across relaunch as well as
  polls. A larger jump starts a new cycle; absolute UTC dates are never held. The provenance
  flag is Mac-local and is neither cached nor synced. A restored prior supplies its date.
  The deadline can be up to an hour from the real reset for the cycle. An expired held
  Weekly deadline survives at most that hour as an unavailable row, with no old number,
  so transient/relaunch recovery cannot manufacture a second reminder cycle.
- Above-day and below-day countdowns are live-verified on the current CLI. Below-hour forms
  (`Nm`, `Ns`, `< 1m`) and absolute UTC resets remain source-derived/synthetic. Minute changes
  best fit truncation; an unknown exact reset second leaves sub-minute rounding ambiguity.
  Finer readings do not refine a held deadline until that open question is settled.

## Accounts and isolation gate

Every process and Terminal script strips inherited `DEVIN_*` and `XDG_*`, then applies all
four account-local paths (`XDG_DATA_HOME`, `XDG_CONFIG_HOME`, `XDG_CACHE_HOME`,
`XDG_STATE_HOME`), or unsets them for the built-in login. Login and logout also force
`--process-model in-process`. Sign-in uses Terminal with exit-signalled completion.
On 3000.17.16, `auth login` waits for the user to choose **1 Log in with browser**; it does
not automatically open a browser before that choice.

Fresh-home signed-out reads are verified on both the contributor's and maintainer's versions:
they name the isolated credentials location and do not fall back to the default login.
**Fresh-home sign-in plus an isolated usage read remains pending. Multi-account must not
merge or be called proven until that succeeds and the default credential file's metadata
is confirmed unchanged.** No credential contents are needed for this check.

The implementation uses the shared 20-account tested envelope and existing setup/scheduler
seams. Its default-login identity is weak email: there is no before/after identity refusal,
remembered-account storage or strong-identity display merge. The newer CLI reports a user ID,
but adopting a stronger identity is outside this change. No version floor or dedicated Devin
demo poses are added; render-only fixtures remain inert.

## Poll side effects and evidence limits

Ten maintainer PTY `/usage` reads on 3000.17.16 left `sessions`, `prompt_history`,
`message_nodes`, `rendered_commits` and transcripts at zero. Thus the per-poll session/history
blocker did not occur on that account/version. The temporary “Starting session” text did not
mean a persisted session. There was no model prompt or token consumption in these reads.

Each Python-harness poll left approximately one six-byte stale session lock and three log files,
about 87 KB. One final merged Swift read also kept those database/transcript counts at zero
and the default credential metadata unchanged; it left one six-byte lock and three logs,
109,161 bytes. Rotation did not trigger at that volume. No MCP servers/hooks started, but none were
configured: behavior with configured global servers or hooks is unverified. No new CLI version
was downloaded. Filesystem evidence cannot exclude a network update check.

The official [`auto_update` setting](https://docs.devin.ai/cli/reference/configuration/config-file#auto_update-user-only)
disables background installation when false but still checks for updates. No documented full
check-off switch was found. Headroom does not modify the user's CLI configuration. Lock/log
growth and the remaining side-effect gaps are tracked in `BUGS.md`.

## Evidence provenance

- **Contributor, 2026-12-07/08, Max, 3000.14.30821 (a09cd7f323ee):** live auth status,
  isolated signed-out status, Weekly `/usage`, read-only RPC dispatch in CLI logs. ACP
  inspection found no requestable quota method (`_cognition.ai/billingInformation`: -32601).
  That older binary was unavailable for a maintainer rerun.
- **Maintainer, 2026-12-11, Free, 3000.17.16:** live Daily + Weekly panel/footer agreement,
  selected/unselected autocomplete markers, capability/resize requirements, ten-poll side-effect
  inventory and fresh-home signed-out isolation. Sanitized selection fixtures and parser tests
  pin the read shapes; private raw captures are not committed.
- **Native checks:** package build; 2,867 normal Core tests plus 97 serial process tests;
  557 Mac app tests; iOS app/widgets build; macOS 15 bundle compatibility. Headless captures
  cover Standard/Compact live and no-quota in both themes, eight-card shelf and eight-pill
  4.5pt row, live Devin home widgets and pinned Lock Screen widgets. The full-usage capture
  caught narrow large Vessel Hero overflow at two 100% values; tighter divider spacing fixes
  it for every provider while retaining the approved numeral size. The older full loading
  harness stops at its all-provider checkpoint because the product exposes six explicit pills;
  that harness gap is recorded separately in BUGS.md, not counted as a passing render sweep.
- **Still unverified:** signed-in isolated usage, below-hour/absolute reset displays, no-quota
  account, configured MCP/hooks, update-check network behavior, and live native popover
  acceptance. Headless renders prove settled layout only.
