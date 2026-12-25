#!/usr/bin/env python3
"""sls_info.py <screen-id>... : one TSV row per screen session, read-only.

Columns: screen_id, frontend, state, model, effort, subagents, context, last_active

  frontend    claude | codex | -   (which agent runs under that screen, from the
              process tree, not from the session name)
  state       claude: the session's own status (busy/idle/waiting) from
              ~/.claude/sessions/<pid>.json; codex: busy/idle from its rollout log,
              "new" before its first prompt (model/effort then from the flags it
              was started with, e.g. sn's -m/-c, else from its config)
  model       newest model the session used ("claude-" prefix dropped)
  effort      newest reasoning effort, if recorded
  subagents   claude: subagent transcripts written in the last 5 minutes; codex: -
  context     input tokens of the newest model call (prompt size, "142k")
  last_active time since the session's transcript/rollout last changed (7m, 3h, 2d)

Any field it can't read is "-". Never prints message text, only metadata.
Bounded: reads at most the last 4 MB of each transcript.
"""
import glob
import json
import os
import re
import sys
import time

HOME = os.path.expanduser("~")
CLAUDE_PROJECTS = os.environ.get("SCOOT_RIM_AGENT_PROJECTS", os.path.join(HOME, ".claude", "projects"))
CLAUDE_SESSIONS = os.path.join(HOME, ".claude", "sessions")
CODEX_SESSIONS = os.path.join(HOME, ".codex", "sessions")
TAIL_BYTES = 4 << 20
SUBAGENT_LIVE_SECS = 300
NOW = time.time()


def proc_children():
    kids = {}
    for st in glob.glob("/proc/[0-9]*/stat"):
        try:
            with open(st) as f:
                data = f.read()
            # comm may contain spaces/parens; ppid is the 2nd field after the last ')'
            ppid = int(data.rsplit(")", 1)[1].split()[1])
            pid = int(st.split("/")[2])
        except (OSError, ValueError, IndexError):
            continue
        kids.setdefault(ppid, []).append(pid)
    return kids


def descendants(root, kids):
    out, todo = [], [root]
    while todo:
        p = todo.pop()
        for c in kids.get(p, []):
            out.append(c)
            todo.append(c)
    return out


def argv(pid):
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            return [a.decode("utf-8", "replace") for a in f.read().split(b"\0") if a]
    except OSError:
        return []


def frontend_of(pid):
    a = argv(pid)
    names = [os.path.basename(x) for x in a[:2]]
    if "claude" in names:
        return "claude"
    if "codex" in names:
        return "codex"
    return None


def tail_lines(path):
    try:
        size = os.path.getsize(path)
        with open(path, "rb") as f:
            f.seek(max(0, size - TAIL_BYTES))
            data = f.read()
    except OSError:
        return []
    lines = data.split(b"\n")
    if size > TAIL_BYTES:
        lines = lines[1:]  # first line is probably cut
    return lines


def kfmt(n):
    if not isinstance(n, int) or n <= 0:
        return "-"
    return f"{n // 1000}k" if n >= 1000 else str(n)


def age_min(path):
    """Time since the file last changed: 7m, 3h, 2d."""
    try:
        m = int((NOW - os.path.getmtime(path)) / 60)
    except OSError:
        return "-"
    if m < 120:
        return f"{m}m"
    if m < 2880:
        return f"{m // 60}h"
    return f"{m // 1440}d"


def codex_defaults():
    """(model, effort) from ~/.codex/config.toml top level, for a session with no rollout yet."""
    model = effort = None
    try:
        with open(os.path.join(HOME, ".codex", "config.toml")) as f:
            for line in f:
                line = line.strip()
                if line.startswith("["):
                    break
                m = re.match(r'^(model|model_reasoning_effort)\s*=\s*"([^"]*)"', line)
                if m and m.group(1) == "model":
                    model = m.group(2)
                elif m:
                    effort = m.group(2)
    except OSError:
        pass
    return model, effort


def codex_launch_args(pids):
    """(model, effort) from a Codex process's own command line, None where not given.

    sn passes both explicitly (-m MODEL -c model_reasoning_effort="E"), so this is
    what a session will really use before its rollout exists, which config.toml
    is not."""
    for p in pids:
        a = argv(p)
        if frontend_of(p) != "codex":
            continue
        model = effort = None
        for i, x in enumerate(a):
            nxt = a[i + 1] if i + 1 < len(a) else ""
            if x in ("-m", "--model"):
                model = nxt
            elif x.startswith("--model="):
                model = x.split("=", 1)[1]
            elif x in ("-c", "--config"):
                m = re.match(r'^model_reasoning_effort\s*=\s*"?([^"]*)"?$', nxt)
                if m:
                    effort = m.group(1)
                m = re.match(r'^model\s*=\s*"?([^"]*)"?$', nxt)
                if m:
                    model = m.group(1)
        if model or effort:
            return model, effort
    return None, None


def claude_row(pids):
    meta = None
    for p in pids:
        jf = os.path.join(CLAUDE_SESSIONS, f"{p}.json")
        if os.path.exists(jf):
            try:
                with open(jf) as f:
                    meta = json.load(f)
                break
            except (OSError, ValueError):
                pass
    if not meta:
        return ["-"] * 6
    state = meta.get("status") or "-"
    sid, cwd = meta.get("sessionId", ""), meta.get("cwd", "")
    tr = os.path.join(CLAUDE_PROJECTS, re.sub(r"[^A-Za-z0-9]", "-", cwd), f"{sid}.jsonl")
    model = effort = None
    ctx = None
    for raw in reversed(tail_lines(tr)):
        if not raw.strip():
            continue
        want_msg = model is None and b'"assistant"' in raw
        want_eff = effort is None and b'"effort"' in raw
        if not (want_msg or want_eff):
            continue
        try:
            d = json.loads(raw)
        except ValueError:
            continue
        if d.get("isSidechain"):
            continue
        if want_eff and isinstance(d.get("effort"), str) and d["effort"]:
            effort = d["effort"]
        msg = d.get("message") if isinstance(d.get("message"), dict) else {}
        if want_msg and msg.get("role") == "assistant" and isinstance(msg.get("model"), str) \
                and msg["model"] != "<synthetic>":
            model = msg["model"]
            u = msg.get("usage") or {}
            ctx = sum(u.get(k) or 0 for k in ("input_tokens", "cache_read_input_tokens",
                                                 "cache_creation_input_tokens"))
        if model is not None and effort is not None:
            break
    sub_dir = os.path.join(os.path.dirname(tr), sid, "subagents")
    subs = 0
    for s in glob.glob(os.path.join(sub_dir, "*.jsonl")):
        try:
            if NOW - os.path.getmtime(s) < SUBAGENT_LIVE_SECS:
                subs += 1
        except OSError:
            pass
    return [state, re.sub(r"^claude-", "", model or "-"), effort or "-", str(subs),
            kfmt(ctx), age_min(tr)]


def codex_rollout(pids):
    # the rollout file the process holds open
    for p in pids:
        for fd in glob.glob(f"/proc/{p}/fd/*"):
            try:
                t = os.readlink(fd)
            except OSError:
                continue
            if t.startswith(CODEX_SESSIONS) and os.path.basename(t).startswith("rollout-"):
                return t
    # No cwd-based fallback: two Codex sessions in one folder would both claim the
    # same rollout. Codex holds its rollout open from the first prompt on, so a
    # session with no open rollout simply hasn't been sent anything yet.
    return None


def codex_row(pids):
    ro = codex_rollout(pids)
    if not ro:
        # nothing sent yet: show what it will use -- its own flags first
        model, effort = codex_launch_args(pids)
        dm, de = codex_defaults()
        return ["new", model or dm or "-", effort or de or "-", "-", "-", "-"]
    model = effort = state = None
    ctx = None
    for raw in reversed(tail_lines(ro)):
        if not raw.strip():
            continue
        try:
            d = json.loads(raw)
        except ValueError:
            continue
        p = d.get("payload") if isinstance(d.get("payload"), dict) else {}
        t, pt = d.get("type"), p.get("type")
        if state is None and t == "event_msg" and pt in ("task_complete", "turn_aborted"):
            state = "idle"
        elif state is None and t == "event_msg" and pt == "task_started":
            state = "busy"
        if ctx is None and t == "event_msg" and pt == "token_count":
            last = ((p.get("info") or {}).get("last_token_usage") or {})
            ctx = last.get("input_tokens")
        if model is None and t == "turn_context":
            model, effort = p.get("model"), p.get("effort")
        if model is not None and state is not None and ctx is not None:
            break
    return [state or "-", model or "-", effort or "-", "-", kfmt(ctx), age_min(ro)]


def main():
    kids = proc_children()
    for sid in sys.argv[1:]:
        try:
            root = int(sid.split(".", 1)[0])
        except ValueError:
            print("\t".join([sid, "-"] + ["-"] * 6))
            continue
        desc = descendants(root, kids)
        fe = None
        for p in desc:
            fe = frontend_of(p)
            if fe:
                break
        if fe == "claude":
            row = claude_row(desc)
        elif fe == "codex":
            row = codex_row(desc)
        else:
            row = ["-"] * 6
        print("\t".join([sid, fe or "-"] + row))


if __name__ == "__main__":
    main()
