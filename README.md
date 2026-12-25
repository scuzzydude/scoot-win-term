# scoot-win-term

Part of the `scoot` family (`scoot`, `scoot-chat`, `scoot-pmp`). Replaces
MTPuTTY with Windows Terminal as the central place to manage Claude Code
agent sessions across multiple Linux AI servers.

Two halves, one contract — a JSONL manifest file each server writes and
the Windows side reads over SSH:

```
linux-agent/   sn shell function + manifest writer (deployed per server)
src/           PowerShell: PuTTY/MTPuTTY -> Windows Terminal converter,
               cross-server manifest reader + tab launcher
```

See `PLAN.md` for the full design (architecture, manifest schema,
session-backend abstraction, milestones, verification steps), and
`README_2nd_PC.md` for setting this up on an additional Windows machine.

## Linux agent

Deployed to each AI server. Adds a `sn` shell function that prompts for
a session name + purpose, starts a background session (GNU `screen` by
default, pluggable via `$SCOOT_TERM_BACKEND`), launches Claude Code
inside it, and records the session in `~/.scoot-term/manifest.jsonl`.

Install (per server):

```bash
git clone https://github.com/scuzzydude/scoot-win-term.git ~/scoot-win-term
echo 'source "$HOME/scoot-win-term/linux-agent/shell-integration.bash"' >> ~/.bashrc
```

Requires an existing `claude()` wrapper in `.bashrc` that launches Claude
Code the way you want (`sn` calls it, doesn't replace it).

### Harness: Claude Code or Codex

The program a session runs (Claude Code or Codex) is its **harness**. The word
is set once, as `SN_HARNESS_LABEL` in `linux-agent/lib/harness.sh`, so it's easy to
rename. With no harness given and `SN_FRONTEND` unset, `sn` asks:

```
Harness: 1. Claude Code, 2. Codex [1]:
```

Enter picks Claude Code, so a plain `sn` works as before.

```bash
sn                       # asks; Enter = Claude Code
sn claude                # Claude Code with its own defaults
sn claude -m MODEL -e E  # passed as --model / --effort
sn codex                 # Codex on $SN_CODEX_MODEL at $SN_CODEX_EFFORT
sn codex -m MODEL -e E   # override either at start
```

- **Codex defaults** are `SN_CODEX_MODEL` (default `gpt-6-sol`) and `SN_CODEX_EFFORT`
  (default `xhigh`). They go on Codex's command line as
  `-m MODEL -c model_reasoning_effort="E"`. `~/.codex/config.toml` is left alone,
  so a plain `codex` typed by hand still uses whatever that file says.
- **The context window is not passed.** Codex uses the `model_context_window` from
  `config.toml` if one is set, otherwise its own figure for the model. With
  `model_context_window = 272000`, a live `gpt-6-sol` session reported 258400
  (Codex keeps 5% back).
- **Model metadata.** Codex CLI 0.154 has no built-in metadata for `gpt-6-sol` (or
  `gpt-6.2-sol`). It warns "Model metadata ... not found" and runs on fallback
  metadata. Sessions work, but treat Codex's context and token-limit figures for those
  models as approximate.
- **Sandbox and approvals.** `sn` runs `$SN_CODEX_CMD` (default `codex`). Put sandbox
  and approval flags there, for example on a host where Codex's own sandbox can't start.
  `sn` doesn't choose them for you.
- **Options go after the subcommand.** `$SN_CODEX_CMD`'s first word is the program
  and the rest are options. `sn` and `scoot-rim restore-plan` put those options after
  `resume ...`, because Codex 0.154 ignores `-c` overrides given before `resume`.
- **First run in a folder.** Codex asks whether to trust the folder. Answering Yes
  writes a `[projects."<folder>"]` entry into `~/.codex/config.toml`. To keep that file
  unchanged, answer No (Codex quits) or pass the trust for that run instead:
  `-c projects.<folder>.trust_level=trusted` in `$SN_CODEX_CMD`. This form works only
  for a folder path with no dots in it. Trusting a folder lets its own Codex config
  and hooks load, so `sn` doesn't do it for you.
- **Update prompt.** When a newer Codex exists, it asks first. "Skip" changes only
  `~/.codex/version.json`. `-c check_for_update_on_startup=false` stops the question.
- **Queued messages.** `codex queue --thread <uuid> --message TEXT` wakes an idle
  Codex session. The text arrives as an ordinary user prompt and runs as a full turn
  under the session's approval and sandbox settings, so never queue text you
  wouldn't type yourself.
- **Names.** `sn` rewrites the name's brackets to match the harness. `[Coach]_X`
  becomes `(Coach)_X` for Codex, and back again for Claude Code.
- **Tab title.** Claude Code sets the title from `--name`. Codex has no `--name`, so
  `sn` prints the title escape itself just before Codex starts, and passes
  `-c tui.terminal_title=[]` so Codex doesn't replace it with its own. Through
  `screen` this reaches the outer terminal only if `~/.screenrc` passes window titles
  through (a `termcapinfo ... hs:ts=...` line).
- **Event log.** Codex writes its rollout file only when the first prompt is sent,
  so its binder waits up to 30 minutes (Claude Code's: 90 s). Two Codex sessions
  started in one folder inside that window can't be told apart. The first new
  rollout goes to whichever binder sees it first.

Two more commands for managing sessions once you've got several running:

- `sls` — lists every live `screen` session on this server straight from
  `screen -ls` (no manifest involved), with a number to attach to;
  automatically does `-d -r` instead of a plain `-r` for a session
  that's attached elsewhere, so taking it over never just errors out.
  By default it shows only captain sessions (`[Captain]_*`, `(Captain)_*`) and Coach
  (`[Coach]_*`, `(Coach)_*`), with a "list all sessions" entry to see the rest;
  `sls all` goes straight to the full list. If neither is live it shows
  everything. Columns, read from each session's own files by
  `linux-agent/lib/sls_info.py` (read-only, metadata only, about 0.2 s for 40 sessions):

  | Column | Claude Code | Codex |
  |---|---|---|
  | State | its own status: busy / idle / waiting / shell | busy / idle from its rollout; `new` before the first prompt |
  | Model, Effort | newest model and reasoning effort used | from the rollout; while `new`, from its own command line (what `sn` passed), else `~/.codex/config.toml` |
  | Sub | subagents that wrote in the last 5 minutes | `-` |
  | Ctx | prompt size of the newest model call | same |
  | Last | time since its transcript changed (7m, 3h, 2d) | time since its rollout changed |

  **Front-end notation:** `[Role]_Name` runs Claude Code, `(Role)_Name` runs Codex —
  `[Coach]_SteveAI` vs `(Coach)_SteveAI`. The front-end is read from the process tree,
  not the name, and a name whose brackets don't match gets a `*`.
  Without `python3` the columns show `-` and State falls back to the old
  transcript-tail check (idle / waiting). If nothing's live — or you
  pick the trailing "session history" entry — it falls back to the
  directories Claude Code and Codex actually ran in (from their own
  session stores, newest first, with a Harness column; `codex exec` runs
  are left out) and starts `claude --continue`, or for a Codex row
  `codex resume --last` on `sn`'s Codex model and effort, in whichever one
  you pick.
- `st [message]` — from inside a running session, sets a one-line status
  shown by `Start-AgentSession.ps1` on Windows — use it to push a
  progress update without re-attaching from elsewhere.

### Event log (`scoot-rim`)

`manifest.jsonl` answers *"what can I attach to right now"* — it's a snapshot,
and an ended session is simply dropped from it. That's the wrong shape for
*"what was running before the host rebooted, and what was left unfinished"*.

So alongside it, `~/.scoot-rim/events.jsonl` records **transitions** rather than
state: `session_start`, `agent_bound`, `session_exit`, plus optional
`claim`/`release`/`handoff`/`defer`/`resume`/`escalate`/`decide`. Current state is
a fold over the log, so restart recovery needs no separate mechanism — anything
with a `session_start` and no `session_exit` was live at shutdown.

```bash
linux-agent/scoot-rim live          # the recovery set: started, not exited
linux-agent/scoot-rim doctor        # is the registry complete enough to trust?
linux-agent/scoot-rim register      # run INSIDE a session — records it exactly
linux-agent/scoot-rim adopt         # run OUTSIDE — pick up sessions not in the log
linux-agent/scoot-rim restore-plan  # what a reboot recovery WOULD run (prints only)
linux-agent/scoot-rim reconcile     # close sessions the backend says are gone
linux-agent/scoot-rim open          # defer/escalate with no resume/decide
linux-agent/scoot-rim tail 20
```

**Completeness.** A log that misses sessions is worse than no log, because
anything consulting it silently gets the wrong answer for exactly the sessions it
doesn't know about. `doctor` reports the three ways it can be incomplete —
MISSING (live but unlogged), STALE (logged but gone), UNBOUND (no agent id) —
and exits non-zero while any remain.

Two ways in, differing in what they can know:

- **`register`**, from *inside* a session, is exact: `$STY` is the backend id and
  `$CLAUDE_CODE_SESSION_ID` is the agent's own session id. Idempotent, so it's
  safe to run on every shell startup — and it is the **only** way to capture the
  agent id.
- **`adopt`**, from *outside*, is best effort: backend id and launch directory
  (via `/proc/<pid>/cwd`), but **not** the agent id. Adopted sessions show as
  UNBOUND until `register` runs inside them.

`adopt` can't get the agent id, and this was established by trying: the agent
doesn't hold its conversation file open, doesn't carry
`CLAUDE_CODE_SESSION_ID` in its own environ (it exports it to children), and
encoding cwd → project dir breaks once a directory has been renamed after the
session started — which has happened here.

Two things worth knowing:

- **`reconcile` is required, not optional.** `sn` returns when you *detach*, not
  when the session ends, and a killed session never logs its own exit. Without a
  periodic `reconcile` (cron/systemd timer), dead sessions look live forever.
- **`agent_bound` is what makes restore meaningful.** Resuming by *directory*
  (`claude --continue`) picks the most recent conversation there, which is wrong
  once a directory has hosted several. `sn` snapshots the existing conversation
  ids before launch and a detached watcher records the *new* one, so
  `restore-plan` can emit `claude --resume <id>`. Where no id was captured it
  falls back to `--continue` and labels that line APPROXIMATE. A Codex session
  shows its agent id as `codex:<uuid>` (`codex:` while unbound), and restores as
  `codex resume <uuid>` (or an APPROXIMATE `codex resume --last`) on the model and
  effort recorded in its `session_start`.

Design rationale lives outside this repo (it's the first step of a planned
`scoot-rim-agentd` service); this layer deliberately needs no daemon.

## Windows side

PowerShell, run from `cmd.exe` or PowerShell.

**M1a — import PuTTY sessions into Windows Terminal:**

```batch
powershell -File src\Convert-PuttyToTerminal.ps1 -WhatIf
powershell -File src\Convert-PuttyToTerminal.ps1
```

Writes a fragment JSON under
`%LocalAppData%\Microsoft\Windows Terminal\Fragments\scoot-win-term\` —
never touches your real `settings.json`. Re-running it updates profiles
in place (deterministic GUIDs) instead of duplicating them.

MTPuTTY's own grouping/colors aren't imported yet (M1b, format still
unconfirmed) — only raw PuTTY registry sessions for now.

**M2b — list and open live agents across your servers:**

Edit `src\servers.conf` (pipe-delimited `hostname|label|color`) to list
your AI servers, then:

```batch
powershell -File src\Start-AgentSession.ps1
```

Lists every live session across all servers (via SSH — key-based auth
must already work, no password prompts) and opens your pick in a new
Windows Terminal tab, attached.
