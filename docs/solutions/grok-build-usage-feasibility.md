---
title: Grok Build usage works through official CLI-owned authentication
date: 2026-08-31
category: provider-integration
tags: [grok, cli, usage, authentication, account-isolation]
---

# Grok Build usage feasibility

## Decision

Grok is feasible as a Headroom subscription provider without a paid plan. The official Grok
Build CLI owns login and credential storage. Headroom first asks the CLI's ACP
`x.ai/billing` method; when the installed CLI reports that method unavailable, Headroom reads
the official CLI-owned credential and calls the CLI billing HTTP surface as a transport
fallback. Neither path submits a model prompt.

The HTTP path is a transport fallback, not a private credential-minting flow: Headroom never
creates, refreshes, or rewrites the CLI credential and never logs the token, user identifier,
raw response, or account identity.

## Live verification

Verified on 2026-08-31 with Grok Build `1.0.13` and a free xAI account:

- `grok login --device-auth` wrote `~/.grok/auth.json` with mode `0600`.
- The file contained one first-party `https://auth.x.ai::…` OIDC record with the token and user
  identifier shapes expected by `GrokAuthBlob`; values were not printed or retained.
- `swift run Headroom --probe-grok` returned a live weekly window with zero usage and a genuine
  scheduled period end through the HTTP fallback.
- The same probe succeeded with `PATH=/usr/bin:/bin`, resolving the native user-local install at
  `~/.grok/bin/grok` from a Finder-like environment.
- Signing the same account into an explicit isolated `GROK_HOME` produced the same live window.
  After official `grok logout` removed that isolated credential, the isolated probe returned
  login-required instead of falling back to the built-in account.
- Standard `grok login` in a fresh isolated home wrote its mode-`0600` credential before the
  successful process exit and immediately produced the same live snapshot. Official logout
  removed only that isolated credential. Neither supported login flow reproduced a successful
  wrapper exit with no readable auth file.
- An Apple Development-signed Headroom bundle on macOS 26.5.1 returned the live weekly window
  under `PATH=/usr/bin:/bin`.
- The sanitized live response carried `currentPeriod`, `billingPeriodStart`,
  `billingPeriodEnd`, `isUnifiedBillingUser`, `onDemandCap`, `onDemandUsed`, and
  `prepaidBalance`. The three overage/balance values were all zero; there was no
  `subscriptionTier` value.

xAI currently advertises Grok Build on its free plan while hiding the CLI's visible `/usage`
command for free and X Basic accounts. The billing status surface nevertheless returned enough
scheduled weekly-period evidence for Headroom's meter:

- <https://x.ai/pricing>
- <https://x.ai/build/changelog>

## September 2026 onboarding recheck

On 2026-09-18, the installed Grok Build `1.0.13` again returned a live weekly
snapshot through the HTTP fallback, including under `PATH=/usr/bin:/bin`. A fresh
isolated `GROK_HOME` reported login required rather than reading the built-in account.
Generated Terminal scripts were executed against a fake CLI to verify that built-in
login clears `GROK_HOME` and an extra account uses only its selected home. The
clipboard fallback now names the resolved executable path, since Terminal may not
have `~/.grok/bin` on `PATH` even when Headroom found the CLI.

## PR 125 local verification (2026-09-18)

Grok Build `1.0.34 (3736acbc8658) [stable]` returned `RESULT: live Grok snapshot via http, parsed 1 window(s)` with a Weekly 0% used window and scheduled reset evidence. A fresh isolated home returned `RESULT: login required`. The attachment's `GROK_HOME=$(mktemp -d) swift run Headroom --probe-grok` command did not isolate the diagnostic: `--probe-grok` intentionally clears the inherited variable for its built-in account. The working diagnostic was `swift run Headroom --probe-grok --grok-home <fresh-directory>`.

With `PATH=/usr/bin:/bin`, the clipboard fallback's resolved executable command (`env -u GROK_HOME '<resolved grok path>' login`) started the official device sign-in flow. It was cancelled before authorization (exit status 1); the built-in account was not signed out or replaced. No extra-account login was attempted.

## Grok Build 2.x, the unified build (issue #314, 2026-12-16)

Grok Build `2.0.21 (87734434fd21, public 1.0.112) [unified]` (`https://x.ai/cli/unified/latest`,
`agent-host-2.0.21-macos-aarch64`, SHA-256 matched its published `.sha256`) was run from a
scratch folder only: fresh `HOME` and `GROK_HOME`, an `open -> /usr/bin/false` link first on
`PATH`, `BROWSER=/usr/bin/false`, stdin from `/dev/null`, a 20 s alarm. No account was signed
in; the user's own `~/.grok` (1.0.112) was never touched. Its install script was read, not run.

What was observed:

| Check | 2.0.21 result |
|---|---|
| `grok --version` | `grok 2.0.21 (87734434fd21, public 1.0.112) [unified]` (1.0.112 prints `grok 1.0.112 (87734434fd21)`) |
| `grok usage --help` | "Print your plan's usage limit, or a session's persisted token and cost usage"; `--json` "Print the plan's usage limit as JSON"; no session ID reads the plan's limit and "needs Grok's background service" |
| Signed-out `grok usage --json` | exit 1 after about 1 s, stdout empty, stderr `Error: Not signed in. To authenticate without a browser, run: grok login --device-code`; no browser or input attempt in its log; no process left running |
| Which login file is read | The CLI logs it (`AuthManager::new`, scope `cursor::session`). With `GROK_AUTH_PATH` set it read that path instead of `$GROK_HOME/auth.json`; it also logs whether `GROK_AUTH` (an inline login) is set, and its strings say an unparsable `GROK_AUTH` falls back to the file. 1.0.112 carries both names too |
| ACP `x.ai/billing` over `grok agent stdio` | `-32601 Method not found` (signed out). 1.0.112 answers the same, so on 1.x the HTTP fallback was already the path that worked |
| `grok login --help` | `--device-auth`, alias `--device-code`; same on 1.0.112, so the handoff's flag still works |
| Writes outside `GROK_HOME` | about 350 MB unpacked into `$HOME/.grok/runtime` on first run, whatever `GROK_HOME` says |

The embedded documentation (the binary's own strings) adds: signed out, `grok usage` "says you
are not signed in, on stderr, and exits 1 with nothing on stdout"; a background service too old
to report usage, or the "shell route", also exits 1 with a sentence on stderr; "A deployment
that meters its own turns prints `Usage limits are managed by your team.` ... and exits 0". The
background service's script computes the plan record as `{period, usedPercent, resetsAtMs}`
(`usedPercent` 0–100, `resetsAtMs` Unix ms, `period` weekly or monthly), and the binary's
serializer strings carry `PlanUsage` with `period`, `usedPercent`, `resetsAtMs`,
`partialFailure`, inside an internally tagged `AccountUsage` (`planUsage`, `managedByTeam`,
`apiKey`, `modelEndpoint`, `noBillingData`).

`grok usage` is not on every 1.x: 1.0.112 has it (same help text as 2.0.21), but 1.0.13
(`grok 1.0.13 (5e9a58528b76)`, fetched from `https://x.ai/cli/grok-1.0.13-macos-aarch64`, which
publishes no `.sha256`; only `--version` and `--help` were run) lists no `usage` among its
commands and reads `grok [OPTIONS] [PROMPT] [COMMAND]`, so there `usage --json` would be a prompt.

What Headroom does on 2.x (`GrokUsageCommandSource.swift`): `grok --version` routes 2.0 and
later to `grok usage --json`, the only other command in the closed `GrokCommand` set; older or
unreadable versions keep the 1.x path unchanged. Because of 1.0.13, the version is read right
before every `usage` run and a 2.x verdict is never reused; only an older-than-2.0 verdict is
remembered for timer polls (per resolved path and modification date, asked again on a user
request), since the 1.x path runs no `usage`. Both run from `~/Library/Application
Support/Headroom/GrokProbe`. Classification reads exit status and stdout only: exit 1 with
empty stdout is signed out when the account's `auth.json` holds no `cursor::session` record
(missing, unreadable, or only a 1.x `auth.x.ai` record that 2.x does not read, the usual state
just after upgrading), and transient when it holds one; every unmatched case is transient. The
`cursor::session` token is never taken or sent: `GrokAuthBlob.parse` throws `newerClientLogin`
for any file with that record and no usable first-party record, so the HTTP fallback sends
nothing and the row reads "Couldn’t read Grok Build 2 usage" instead of "sign-in data is
unreadable. Sign in again". Only the record's `email` is read, for identity, including when an
unusable `auth.x.ai` record sits beside it. The parser also refuses a truthy `partialFailure`,
a `resetsAtMs` outside plausible milliseconds, and a reset not after the reading's time; a
`usedPercent` above 100 is kept and clamped for display, as for every provider. Every read and
sign-in handoff clears `GROK_AUTH_PATH` and `GROK_AUTH`.

Unverified, needing one signed-in 2.x capture (BUGS.md):

- The JSON envelope of a signed-in `grok usage --json`. The parser takes a record with
  `usedPercent` and `resetsAtMs` from the top level or exactly one direct child object and
  refuses anything else as "Headroom can’t read this Grok Build version’s usage yet". The
  fixtures in `GrokBuild2Tests` are synthetic.
- Whether `grok usage --json` makes any model call (its documentation says it reads the plan's
  limit from the background service), and whether a signed-in run leaves a background service
  running after it exits.
- Whether `grok logout` on 2.x removes the `cursor::session` record (if it leaves it, a
  signed-out row reads transient rather than Sign In).
- What 2.x keeps in `auth.json` after an upgrade from 1.x; when a usable `auth.x.ai` and a
  `cursor::session` record both exist, the email comes from the `auth.x.ai` one.
- Whether the background service runs in the CLI's process group (each read ends that group)
  and whether the first-run unpack fits the 30 s deadline (BUGS.md).

## Remaining boundaries

This run does not validate active subscription overage semantics because the live account had
no on-demand cap, spend, or prepaid balance. Keep that UI unsurfaced until a genuine non-zero
capture establishes the units and product meaning.

The executable-locator migration also remains blocked. Runtime verification covers the native
`~/.grok/bin` install and a sparse `PATH` in both SwiftPM and a signed bundle. Deterministic tests
cover version-manager precedence, Homebrew fallback selection, missing and non-executable
candidates, and an executable disappearing before ACP spawn. Actual Homebrew/version-manager
installs and macOS 15 Sequoia still need runtime characterization.
