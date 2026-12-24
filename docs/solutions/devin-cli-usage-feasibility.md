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
PTY in Headroom's owner-only `DevinProbe` directory. The trust override applies to
that directory only. In-process mode avoids the shared CLI daemon. Every phase is bounded;
teardown closes the master before terminating/reaping the process group.

The directory holds one file, Headroom's own Devin project config `.devin/config.json`
(`DevinCLI.probeProjectConfig`), which sets every `read_config_from` import to `false`. The
CLI's shipped reference (`reference/configuration/config-file.mdx`, `read-config-from.mdx`,
`global-vs-local.mdx`) documents `read_config_from` as a project setting that outranks the
user config, and documents that by default the CLI imports MCP servers, rules and skills from
Claude Code, Cursor, Windsurf, OpenCode, Zed and other tools' files. The probe writes the file
before every launch (both accounts kinds, `auth status` included) and starts no `devin` process
if it cannot. The user's own Devin config is never read, written or overridden.

Before typing `/usage`, the current screen must contain both `Devin CLI` and `Ask Devin`,
without a login, trust or MCP interruption, including after the boot settle. Before the
single carriage return, exactly one slash-command row must have its command on an explicit
background, and that row must be `/usage` with `Show session usage`. The symbol before the
command and the background's colour are not pinned (see "Marker and themes" below).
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
(The OSC 10/11 replies were dropped on 2026-12-23 and turned out not to be needed; see "Marker
and themes".) Even with the replies, the first frame stayed empty until a resize. The probe makes one
bounded 41×121 then 40×120 resize/SIGWINCH nudge after boot negotiation.

The merged Swift `--probe-devin` also succeeded on this version: Free plan, Daily and
Weekly both 100% remaining. The first Swift runs exposed partial-erase handling and an
inherited `NO_COLOR=1`; the fixed probe pins `TERM=xterm-256color`, clears `NO_COLOR`, and
sets `FORCE_COLOR=2` so the captured selected-row style remains available. The original
compatibility finding and ten-poll inventory used a faithful Python PTY harness, a distinct
evidence source from the successful merged Swift read.

### Kitty keyboard push (2026-12-17, `devin 3000.17.20 (5f23852263c1)`)

From 2026-12-16 every Swift read failed as `devinTransientCapture` (once `devinUnknownUI`),
built-in and isolated alike, on 3000.17.20 and on the still-installed 3000.17.16 binary. When
the probe answers the kitty keyboard query `ESC[?u` with `ESC[?0u`, the CLI pushes keyboard
flags with `ESC[>1u`. The cell reducer treated every `>`-prefixed CSI as an unsupported
display operation, so the whole screen read as empty and no input was ever sent (fail safe).
A capture with the kitty reply withheld shows no push, so the push follows the reply.

Why the 2026-12-11 read passed: until `78af2ad8` (2026-12-16) the reply function measured its
boundary from zero on an offset slice, so a query still in the previous read's tail was
answered again. Logged replay of that old rule against 3000.17.20: the first DA1 (`ESC[c`,
sent before `ESC[?u`) was answered a second time on the next read, so a stray DA1 reply sat in
the CLI's input before it asked `ESC[?u` + `ESC[c`. Reading a DA1 reply before any `?u` reply
is the usual "no kitty support" signal, and the CLI never pushed: three old-rule replays gave
no `ESC[>1u` and a readable boot, while every run with the corrected rule shows the push. The
fix to answer each query once is right; it exposed the reducer gap.

The reducer now consumes exactly the kitty keyboard mode changes, which paint nothing: push
`CSI > flags u` (flags 0–31 or empty), pop `CSI < count u`, set `CSI = flags ; mode u` (mode
1–3). Any other parameter shape with those prefixes, and any `>`/`<`/`=` sequence with another
final byte, still makes the screen unreadable, so it can never authorize Enter. The CLI uses
kitty flag 1 (disambiguate) after the push; Enter and plain text are still sent the legacy
way under that flag. Regression fixture: `devin-real-3000.17.20-boot-autocomplete.stdout`, a
real 3000.17.20 capture (Free, boot with the probe's replies, then `/usage` typed with no
Enter), sanitized: the working-folder line names the probe folder, and the capture held no
email, account, organization or session identifier. The 3000.17.20 autocomplete row reads
`│ /usage  Show session usage of credits / ACUs` on background `48;5;234`, which the
existing gate matches.

### Marker and themes (2026-12-23, `devin 3000.18.2 (b22fc24837bd)`)

On a signed-in Max account, Headroom 1.9 reports `devinUnknownUI` against 3000.18.2.
That CLI paints the selected autocomplete row as
`┃ /usage  Show session usage of credits / ACUs` on background `48;5;234`. The gate
accepted only `│`, so it never sent Enter. Regression fixture:
`devin-real-3000.18.2-boot-autocomplete.stdout`, sanitized: the working-folder line names the
probe folder, the plan line uses a synthetic remaining value, and later autocomplete rows
replace local skill names with generic commands. The 3000.17 `│` fixtures still match.

**Timing.** Devin published 3000.18.2 on 2026-12-22 at 05:34 UTC; Headroom 1.9 was published at
16:57 UTC the same day. The last live acceptance read was 2026-12-17 on 3000.17.20.

The maintainer reproduced it with the official 3000.18.2 build (Free): 1.9's code returned
`unknownUI`, and accepting `┃` gave Daily and Weekly. Reading the row under each documented
`theme_mode` and `unicode_mode` showed the gate also refused settings that predate 3000.18.2:

| Devin setting | Selected row | 1.9 |
|---|---|---|
| `dark`, or auto-detect | `┃` on 234 | refused (marker) |
| `light` | `┃` on 255 | refused (theme question, then colour) |
| `terminal-dark` | `┃` on 40 | refused (marker, colour) |
| `terminal-light` | `┃` on 107 | refused (marker, colour) |
| `unicode_mode: "ascii"` | a plain vertical bar on 234 | refused (marker) |
| `nocolor` | `┃`, no background | refused, and still is |

The light theme never reached the list. Headroom answered OSC 11 with black, so the CLI opened
"Detected dark theme but configured for light. Switch?" (also on 3000.17.20). Answering white
only moves the question to dark-theme users. Left unanswered, every theme boots straight to the
prompt on 3000.17.16, 3000.17.20 and 3000.18.2, so the probe no longer answers OSC 10/11.

The gate now relies on what selection means, not on how it is drawn: one slash-command row
stands out on a background of its own, and it is `/usage`. Two highlighted rows, no highlighted
row, another command, or words before the command still refuse Enter.

Live full reads with this change (auth, gate, Enter, panel, parse): 3000.17.16, 3000.17.20 and
3000.18.2, each on `dark`, `light`, `terminal-dark`, `terminal-light`, auto-detect and ASCII, all
returned Free, Daily and Weekly. `nocolor` refuses on all three. First launches in a new home
read on every version but fail now and then; see `BUGS.md`.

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

**Fresh-home sign-in plus isolated Swift reads passed on 2026-12-17 (3000.17.20, Free).**
Headroom's `loginScript` lines (clear `DEVIN_*`, unset then set the four `XDG_*`, `auth login
--process-model in-process`) signed a scratch home in about 3 s after choosing "1 Log in with
browser"; the owner's browser session was already signed in, so nothing was typed or clicked
in the browser. With the fixed reducer, `--probe-devin --devin-home <scratch>` and the
built-in `--probe-devin` each read Free, Daily and Weekly with resets, three times apiece a
few minutes apart. The default `credentials.toml` kept its inode, size, mtime and SHA-256, and
the default `auth status` still said logged in; `auth logout` under the scratch env signed
only the scratch home out. The browser session was the same Devin account as the default
login, so this proves file-level isolation, not two different accounts. No credential
contents were read.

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
109,161 bytes. Rotation did not trigger at that volume.

**Correction (2026-12-17): MCP servers did start on 2026-12-11.** The 2026-12-11 10:31 probe
log shows 11 MCP servers connecting (stdio servers started, one HTTP server tried), all
imported from the owner's Claude Code files; the earlier "none were configured" was wrong.
On 3000.17.20 a TUI launch without the probe-folder config logged 26 MCP start/connect lines,
and with it logged none, in the same scratch folder and home (control run, 2026-12-17). Every
probe read since the fix logged zero. What the config cannot reach, all documented as
user-only or user-level: MCP servers in the user's own `~/.config/devin/mcp_config.json`
(absent on the measured Mac), Devin Cloud MCP servers and personal plugins (`cloud` import),
and hooks in the user's config (none configured; hook behavior on a probe launch is untested).
The Devin-managed plugin RPCs (`GetAccountManagedPlugins`, `…Bundle`) still run on each read.

**Self-update: no per-launch switch, open cost.** On 2026-12-17 a built-in read on 3000.17.16
downloaded 3000.17.20 (87.7 MB tarball under `~/.local/share/devin/cli/_versions/_download`)
and switched the `current` link mid-read. Every read, and `auth status` alone, rewrites the
account's `cache/devin/cli/cached_version.json` (`{"latest": …}`), consistent with a version
check each time; the network request itself was not captured. The only documented control is `auto_update` (`config-file.mdx`:
"user only"; `false` still checks, it only stops the background install). It cannot be set in
a project config. `--config <PATH>` is documented only as "Configuration file path"; tested in
a scratch home it replaces the user config wholesale, and the CLI wrote `org_id`, shell setup
and theme into the given file. Using it would hide the user's own settings (organization,
proxy) from the probe and leave the CLI writing account data into a Headroom file, so it is
not used. No `DEVIN_*` variable for updates appears in the docs or the binary's strings.
Headroom does not modify the user's CLI configuration.

**Cloud session and per-read files.** The first TUI launch in a fresh home opened the CLI's
cloud handoff to `api.devin.ai`, logged `acp_session_new: session created` with a remote
session id. That home's `config/devin/config.json` holds an `org_id`, written by `auth login`
or by that first launch (15 s apart; not separated). Later launches connect the handoff
(connect, initialize, handshake) on every read without logging a new session. The CLI documents no
switch for this background connection (`handoff.mdx` covers only `/handoff`). Each read also
adds one `session_locks/*.lock` and about three logs under the account's data folder, and
rewrites caches under its cache folder. Lock/log growth, self-update and the remaining
side-effect gaps are tracked in `BUGS.md`.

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
- **Maintainer, 2026-12-17, Free, 3000.17.20 (5f23852263c1):** the kitty-push regression and
  its cause, the real boot/autocomplete fixture, fresh-home sign-in through Headroom's script,
  three isolated and three built-in Swift reads with the default credential unchanged, the
  MCP import opt-out (control and treatment runs), the self-update during a read, and the
  cloud handoff and per-read files above. Zero sessions, prompts, messages, commits and
  transcripts after every read.
- **Still unverified:** two different Devin accounts side by side (both homes were the same
  account), below-hour/absolute reset displays, no-quota account, hooks and user-level Devin
  MCP servers on a probe launch, whether `auto_update=false` stops an install (no newer
  release existed to test), and live native popover acceptance on macOS 26. Headless renders
  prove settled layout only.
