# How Headroom reads your usage

Headroom's rule: you always sign in through each provider's official client, and Headroom reads
the usage that client reports. For Claude, Cursor, Antigravity, Copilot, OpenCode and Devin the client makes the
request itself; Codex and Grok are read with the sign-in their CLI saved, as described below.
Headroom never creates its own sign-ins, reads browser cookies or scrapes private dashboards,
and polling never sends a model prompt or spends your allowance.

## Per provider

- **Claude** reads the 5-hour and weekly windows (and per-model weekly limits, such as Fable)
  from the official `claude` CLI's `/usage` report. Recent CLIs print it with
  `claude -p "/usage"`; older ones get the interactive panel in a pseudo-terminal. Both are a
  free status fetch, not a model call. Headroom deliberately does **not** reuse or mint Claude
  subscription OAuth tokens: Anthropic's Feb 2026 policy prohibits that and enforces it
  server-side. The CLI notes its figures are approximate, based on local sessions on this
  machine, but it carries the official reset windows.
- **Codex/ChatGPT** reads `~/.codex/auth.json` and calls the `wham/usage` endpoint (the same
  data Codex's `/status` shows). If that local session is missing or expires, Headroom shows a
  **Connect/Reconnect Codex** action that opens Terminal and runs the official `codex login`.
  Sign-in stays in the Codex CLI and browser; Headroom never receives passwords, browser
  callbacks or tokens from the flow, and never writes or refreshes the auth file itself.
- **Grok** asks the official `grok` CLI for billing-period usage, preferring its ACP billing
  method and falling back to the CLI's billing HTTP transport. Sign-in stays in `grok login`;
  Headroom only reads the CLI-owned auth and the redacted usage result.
- **Cursor** drives the official `cursor-agent` `/usage` panel in a pseudo-terminal and parses
  its included-usage period. Headroom does not read Cursor's app database or reuse private
  dashboard sessions.
- **Antigravity** is off by default; turn it on in Settings → Accounts. The official `agy` CLI
  1.5.9 or newer reports the Gemini and Claude & GPT quota pools, each with 5-hour and weekly
  windows. Headroom reads only `/usage` and checks that each answer used no model turn or
  tokens. `agy` names no plan, so the Antigravity card shows no plan label. “Show 5-hour windows” and “Show Claude & GPT
  weekly row” in Settings → Appearance apply across the popover, menu bar, widgets, iPhone and
  reminders. A signed-out read opens no
  sign-in page; Headroom then waits for Refresh, the row’s Try Again or a sign-in through
  Headroom. The CLI starts configured MCP servers and writes its own local logs during checks.
  Headroom reads no Keychain item and not your main Antigravity sign-in; for an added account it
  reads only the email from the sign-in file `agy` saved in Headroom's folder. These are
  Antigravity allowances,
  not Gemini app, Gemini CLI or Gemini API usage.
  “Show Colab GPU balance” in Settings → Appearance (off by default) adds your Google Colab
  compute-unit balance under each Antigravity account, read with the official `colab`
  command-line tool: a line in the Standard card and a “Colab” column in Compact on the Mac, and
  a line on the iPhone app's Antigravity card. Colab reports a balance with no limit or reset, so
  it shows as a number with no meter and never reaches the menu bar, widgets or reminders. If you
  type your plan's billing day for an account, the line also counts the days to the next monthly
  grant (“3d”, “today”); Colab doesn't report that date, so Headroom never guesses it. Hovering
  the line on the Mac says when the units refill and, while a runtime runs, Colab's own running
  report. An added Antigravity account needs its own `colab` command, set under “Colab command
  per account”.
- **GitHub Copilot** is off by default; turn it on in Settings → Accounts. It shows one monthly
  AI credit meter for the account signed in to the official `copilot` CLI. Headroom asks the
  CLI's local server for the monthly allowance (no prompt, no session, no credits spent) and
  scans the CLI's session logs under `~/.copilot/session-state/` for usage records. Those logs
  also hold your prompts and tool output: Headroom decodes only the usage records and keeps no
  prompt or tool content. It never reads a Copilot or `gh` token. The logs advance only when
  the CLI runs, so a reading more than 15 minutes old shows as last known with its age, and use
  from VS Code or github.com appears only once the CLI next records it; until then the meter can
  show more room left than you have.
- **OpenCode** is off by default; turn it on in Settings → Accounts. It shows the OpenCode Go
  5-hour, weekly and monthly windows for each Console account signed in to the official
  `opencode` CLI, version 2.2 or newer. Headroom runs the CLI's own usage read
  (`opencode api --standalone experimental.usage.limits`); the CLI makes the request, and
  Headroom never reads an OpenCode credential, calls OpenCode itself or sends a model request. A
  window OpenCode reports as limited reads as fully used. A workspace without a Go plan says so.
  An OpenCode 1.x install shows **About OpenCode 2** instead: moving to 2.x is a one-way upgrade
  of your OpenCode data, so Headroom never runs the read on 1.x and leaves the upgrade to you.
- **Devin** is off by default; turn it on in Settings → Accounts. It checks sign-in and plan
  metadata with `devin auth status` and reads the official `devin` CLI's `/usage` panel in a
  pseudo-terminal (`devin --process-model in-process --respect-workspace-trust false`), showing
  the Weekly window (and Daily on Free/Pro plans) with reset countdowns. The CLI makes the
  read-only status request itself without sending a model prompt or spending quota, and Headroom
  never reads `credentials.toml`.
- **API spend** is optional and off by default. When enabled in Settings, Headroom stores
  provider admin or reporting keys in the macOS Keychain and reads official cost-report
  endpoints: OpenAI organization costs, Anthropic organization cost reports and xAI team
  billing. These keys are separate from CLI subscription login.

> **First launch:** macOS asks "Headroom would like to access data from other apps". That's
> Headroom reading CLI-owned files and driving the official status surfaces. Click **Allow**; if
> you click Don't Allow, affected usage won't appear. Re-grant it later in System Settings →
> Privacy & Security.

## Multiple accounts

Headroom shows any number of Claude, Codex, Grok, OpenCode, Antigravity and Devin subscriptions side by side,
tested up to 20 per provider. Each account refreshes on its own schedule, so one slow read
delays the others by at most one read, and Settings → General shows when a provider's accounts
run slower than the interval you chose.

The built-in account uses the CLI's normal `~/.claude`, `~/.codex`, `~/.grok`,
`~/.local/share/opencode` or `~/.local/share/devin` home, so existing installs need no setup. Additional accounts use
Headroom-owned, owner-only config homes selected with `CLAUDE_CONFIG_DIR`, `CODEX_HOME`,
`GROK_HOME` or (for OpenCode and Devin) the four `XDG_*_HOME` variables, and sign in through the same
official CLIs in Terminal. Headroom never copies one account's credentials into another home.
Codex and Grok also offer device-code sign-in for each account; OpenCode signs in with the
Console device code. OpenCode reports only the active Console workspace, so track a second
workspace as a second account.

Cursor is single-account because Cursor Agent has no isolated config-home mechanism. Copilot is
single-account too: its usage comes from the session logs of the CLI's default home, which a
separate Headroom-owned home would never receive.
Antigravity's main account is `agy`'s own Keychain sign-in. Each added Antigravity account signs
in with `agy` 1.5.18 or newer, which saves that sign-in to a file in the account's Headroom-owned
home instead of the Keychain, so your main sign-in is never replaced. Headroom can't tell which
Google account the main sign-in is, so if you also add that account, it shows twice.

Add, rename or remove accounts in **Settings → Accounts**. Removing an additional account
deletes only its Headroom-owned home; it does not touch the subscription, the built-in CLI login
or other accounts. The menu bar, widgets and iPhone follow each provider's main account, so
compact surfaces keep one stable meaning; the popover shows every account.

## iPhone and iPad

Turn on **Sync usage to iPhone** in Settings → Widgets & iPhone to publish a summary through iCloud Key-Value Store. It
carries provider and account names, window labels, percentages, reset times and freshness. It
never carries CLI credentials, API keys, auth files or provider endpoints. The iPhone and iPad
app and widgets are read-only views of that summary; nothing on the phone talks to a provider
or signs in.

## A second Mac

A second Mac can show your main Mac's usage without signing in to any provider. On the main
Mac, turn on **Share over Tailscale** in Settings → Widgets & iPhone and choose **Pair Device**.
On the second Mac, open Settings → Widgets & iPhone → **Mirror another Mac**, then click the
copied link or enter the address and one-time code.

The second Mac then shows every provider and account the main Mac reports, in its own popover,
menu bar and widgets. The summary travels straight between the two Macs, over Tailscale or,
if you allow it, your local network. No credential leaves the main Mac.

While it mirrors, the second Mac:

- reads no provider itself, publishes nothing to iCloud and shares with no other device;
- asks the main Mac to check when you choose Refresh;
- marks readings "Last read …" when the main Mac has been quiet, and hides a number once its
  reset has passed with no newer reading;
- sends no use-it-up reminders or banked-reset notices, and cannot add, remove or rename
  accounts. Manage those on the main Mac.

**Stop Mirroring** returns the second Mac to its own accounts, as you left them.

## Staying reliable

- Every CLI read has a hard deadline and a guaranteed kill of its whole process group, so a hung
  CLI can never stall the app.
- CLIs are found through your login shell's `PATH`, so a Finder-launched app still finds
  Homebrew, npm, nvm, asdf or mise installs.
- Reads are scheduled per account. Each CLI runs one read at a time, and timer reads back off
  when a CLI is busy, so polling never piles up. The default interval is 5 minutes, with a
  2-minute minimum.
- A failed read keeps the last known numbers, dimmed and labelled with their age, and retries
  on the next cycle. A number past its reset time is hidden rather than shown as current.
- Missing CLIs, signed-out accounts and other setup problems show a specific message and a
  next step. See [Troubleshooting](troubleshooting.md).
