#!/usr/bin/env bash
# scoot-win-term Linux agent: the real `sn` implementation.
# Sourced from .bashrc. Requires the existing claude() wrapper to already
# be defined (unchanged) elsewhere in .bashrc.

SCOOT_TERM_AGENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCOOT_TERM_AGENT_DIR/lib/backend.sh"
source "$SCOOT_TERM_AGENT_DIR/lib/manifest.sh"
source "$SCOOT_TERM_AGENT_DIR/lib/events.sh"
source "$SCOOT_TERM_AGENT_DIR/lib/harness.sh"

# Front-end notation in session names: [Role]_X runs Claude Code, (Role)_X runs
# Codex -- e.g. [Coach]_SteveAI vs (Coach)_SteveAI. sn rewrites the brackets to
# match the front-end it launches; sls flags a name whose brackets don't match
# what is actually running under it.
_sn_notation() {
  local fe="$1" name="$2"
  if [ "$fe" = "codex" ] && [[ "$name" =~ ^\[([^]]+)\](.*)$ ]]; then
    name="(${BASH_REMATCH[1]})${BASH_REMATCH[2]}"
  elif [ "$fe" = "claude" ] && [[ "$name" =~ ^\(([^\)]+)\)(.*)$ ]]; then
    name="[${BASH_REMATCH[1]}]${BASH_REMATCH[2]}"
  fi
  printf '%s\n' "$name"
}

# sn [claude|codex] [-m MODEL] [-e EFFORT]: start a named screen session
# running that harness (see lib/harness.sh for the name). With no harness
# given and $SN_FRONTEND unset, it asks: "Harness: 1. Claude Code, 2. Codex",
# Enter = Claude Code.
#   Codex: model and effort default to $SN_CODEX_MODEL / $SN_CODEX_EFFORT
#          (gpt-6-sol / xhigh), passed on the command line, never read from
#          ~/.codex/config.toml. Launched as $SN_CODEX_CMD (default "codex").
#   Claude Code: -m / -e are passed as --model / --effort only when given;
#          otherwise Claude Code's own defaults apply, as before.
sn() {
  local fe="" model="" effort=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      claude|codex) fe="$1" ;;
      -m|--model) model="${2:-}"; shift ;;
      -e|--effort) effort="${2:-}"; shift ;;
      -h|--help)
        echo "usage: sn [claude|codex] [-m MODEL] [-e EFFORT]"
        return 0 ;;
      *) echo "sn: ${SN_HARNESS_LABEL,,} must be claude or codex, not '$1'" >&2; return 1 ;;
    esac
    shift
  done
  if [ -z "$fe" ]; then
    if [ -n "${SN_FRONTEND:-}" ]; then
      fe="$SN_FRONTEND"
    else
      fe="$(harness_pick)" || return 1
    fi
  fi
  case "$fe" in
    claude|codex) ;;
    *) echo "sn: ${SN_HARNESS_LABEL,,} must be claude or codex, not '$fe'" >&2; return 1 ;;
  esac
  if [ "$fe" = "codex" ]; then
    model="${model:-$SN_CODEX_MODEL}"
    effort="${effort:-$SN_CODEX_EFFORT}"
  fi

  local default_name
  default_name="$(basename "$PWD")"

  local name
  read -r -e -p "Session name [$default_name]: " -i "$default_name" name
  name="${name:-$default_name}"

  local fixed
  fixed="$(_sn_notation "$fe" "$name")"
  if [ "$fixed" != "$name" ]; then
    echo "sn: $(harness_label "$fe") session, so naming it '$fixed'"
    name="$fixed"
  fi

  # Explicit clash handling instead of letting screen's own ambiguous
  # attach-on-clash behavior surprise the user.
  local existing_id
  existing_id="$(backend_list | awk -F'\t' -v n="$name" '$2==n && $3==1 {print $1; exit}')"
  if [ -n "$existing_id" ]; then
    echo "Session '$name' is already running (${existing_id}) — attaching instead."
    eval "$(backend_attach_cmd "$existing_id")"
    return
  fi

  local purpose=""

  # Snapshot the agent's existing conversation ids for this cwd BEFORE launch,
  # so the binder can tell the new one from any that already existed here.
  local pre_sessions launch_cmd
  if [ "$fe" = "codex" ]; then
    pre_sessions="$(events_snapshot_codex_sessions "$PWD")"
    launch_cmd="$(harness_codex_cmd "$name" "$model" "$effort")"
  else
    pre_sessions="$(events_snapshot_sessions "$PWD")"
    launch_cmd="claude"
    [ -n "$model" ] && launch_cmd="$launch_cmd --model $(printf '%q' "$model")"
    [ -n "$effort" ] && launch_cmd="$launch_cmd --effort $(printf '%q' "$effort")"
  fi

  local backend_id
  backend_id="$(backend_start "$name" "$launch_cmd")"
  if [ -z "$backend_id" ]; then
    echo "sn: failed to start backend session '$name'" >&2
    return 1
  fi

  local attach_cmd pid
  attach_cmd="$(backend_attach_cmd "$backend_id")"
  pid="${backend_id%%.*}"
  [[ "$pid" =~ ^[0-9]+$ ]] || pid=""

  manifest_append "$name" "$SCOOT_TERM_BACKEND" "$backend_id" "$attach_cmd" "$PWD" "$purpose" "$pid"
  manifest_prune

  event_append session_start \
    name "$name" \
    backend "$SCOOT_TERM_BACKEND" \
    backend_id "$backend_id" \
    cwd "$PWD" \
    purpose "$purpose" \
    pid "$pid" \
    harness "$fe" \
    model "$model" \
    effort "$effort"
  events_bind_agent_session "$backend_id" "$PWD" "$pre_sessions" "" "$fe"

  eval "$attach_cmd"
}

# _relative_time <epoch> -> "Ns"/"Nm"/"Nh"/"Nd" ago, or "?" if unknown.
_relative_time() {
  local ts="$1"
  if [ -z "$ts" ] || [ "$ts" = "0" ]; then
    echo "?"
    return
  fi
  local now diff
  now=$(date +%s)
  diff=$(( now - ts ))
  if [ "$diff" -lt 60 ]; then echo "${diff}s"
  elif [ "$diff" -lt 3600 ]; then echo "$(( diff / 60 ))m"
  elif [ "$diff" -lt 86400 ]; then echo "$(( diff / 3600 ))h"
  else echo "$(( diff / 86400 ))d"
  fi
}

# _sls_recent_claude_dirs [limit]: prints "<mtime>\t<dir>" for the most
# recently touched Claude Code project directories, most recent first,
# deduped, capped at `limit` (default 200 -- a safety cap, not a display
# limit; _sls_resume_from_history pages through this list 10 at a time).
# Reads Claude Code's own session store directly
# (~/.claude/projects/<encoded-dir>/<id>.jsonl), not scoot-win-term's
# manifest -- each session file's first "cwd" field is its real,
# unencoded working directory.
_sls_recent_claude_dirs() {
  local limit="${1:-200}"
  local count=0
  local mtime path cwd
  while IFS=$'\t' read -r mtime path; do
    [ "$count" -ge "$limit" ] && break
    cwd=$(grep -m1 -o '"cwd":"[^"]*"' "$path" 2>/dev/null | cut -d'"' -f4)
    [ -z "$cwd" ] && continue
    case " ${_sls_seen_dirs:-} " in *" $cwd "*) continue ;; esac
    _sls_seen_dirs="${_sls_seen_dirs:-} $cwd"
    printf '%s\t%s\n' "$mtime" "$cwd"
    count=$((count + 1))
  done < <(find "$HOME/.claude/projects" -maxdepth 2 -name '*.jsonl' -printf '%T@\t%p\n' 2>/dev/null | sort -t $'\t' -k1,1nr)
  unset _sls_seen_dirs
}

# _sls_recent_codex_dirs [limit]: same shape as _sls_recent_claude_dirs,
# from Codex's own session store (~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl,
# whose first line records the cwd). Interactive sessions only: rollouts from
# `codex exec` can't be resumed in the TUI, so they are skipped.
_sls_recent_codex_dirs() {
  local limit="${1:-200}"
  local count=0
  local mtime path head cwd
  while IFS=$'\t' read -r mtime path; do
    [ "$count" -ge "$limit" ] && break
    head=$(head -c 4096 "$path" 2>/dev/null)
    case "$head" in *'"source":"exec"'*) continue ;; esac
    cwd=$(printf '%s' "$head" | grep -m1 -o '"cwd":"[^"]*"' | cut -d'"' -f4)
    [ -z "$cwd" ] && continue
    case " ${_sls_seen_codex_dirs:-} " in *" $cwd "*) continue ;; esac
    _sls_seen_codex_dirs="${_sls_seen_codex_dirs:-} $cwd"
    printf '%s\t%s\n' "$mtime" "$cwd"
    count=$((count + 1))
  done < <(find "${SCOOT_RIM_CODEX_SESSIONS:-$HOME/.codex/sessions}" -name 'rollout-*.jsonl' -printf '%T@\t%p\n' 2>/dev/null | sort -t $'\t' -k1,1nr)
  unset _sls_seen_codex_dirs
}

# _sls_resume_from_history: numbered, paged (25 at a time) list of every
# Claude Code and Codex project directory on record, newest first, oldest
# reachable via 'm' for more; picking one starts a fresh screen session there
# running `claude --continue` or, for a Codex row, `codex resume --last` (Codex's
# --last only looks at sessions recorded for the current folder) with sn's
# Codex model and effort. Deliberately not written to manifest.jsonl -- this
# path exists precisely to work outside that system.
_sls_resume_from_history() {
  local -a dirs=() times=() fes=()
  local total=0
  while IFS=$'\t' read -r mtime fe dir; do
    dirs[$total]="$dir"
    times[$total]="$mtime"
    fes[$total]="$fe"
    total=$((total + 1))
  done < <( { _sls_recent_claude_dirs | sed 's/\t/\tclaude\t/'
              _sls_recent_codex_dirs | sed 's/\t/\tcodex\t/'; } | sort -t $'\t' -k1,1nr)

  if [ "$total" -eq 0 ]; then
    echo "No Claude Code or Codex session history found."
    return
  fi

  local page_size=25
  local offset=0
  local choice
  while :; do
    local end=$(( offset + page_size ))
    [ "$end" -gt "$total" ] && end="$total"

    echo ""
    printf '%-5s %-34s %-12s %-17s %s\n' "" "Name" "$SN_HARNESS_LABEL" "Last Update" "Path"
    local j="$offset" ts
    while [ "$j" -lt "$end" ]; do
      ts="${times[$j]%.*}"
      printf '[%2d] %-34s %-12s %-17s %s\n' "$j" "$(basename "${dirs[$j]}")" \
        "$(harness_label "${fes[$j]}")" \
        "$(date -d "@$ts" '+%Y-%m-%d %H:%M' 2>/dev/null)" "${dirs[$j]}"
      j=$((j + 1))
    done
    echo ""

    local prompt="Resume #"
    [ "$end" -lt "$total" ] && prompt="$prompt, 'm' for more"
    read -r -p "$prompt (Enter to skip): " choice

    if [ -z "$choice" ]; then
      return
    elif [ "$choice" = "m" ] && [ "$end" -lt "$total" ]; then
      offset="$end"
      continue
    elif [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -lt "$total" ]; then
      break
    else
      echo "sls: invalid choice" >&2
      return
    fi
  done

  local dir="${dirs[$choice]}"
  if [ ! -d "$dir" ]; then
    echo "sls: directory no longer exists: $dir" >&2
    return 1
  fi

  local fe="${fes[$choice]}"
  local name
  name="$(_sn_notation "$fe" "$(basename "$dir")")"

  # Same clash handling as sn: a live session with this name wins.
  local existing_id
  existing_id="$(backend_list | awk -F'\t' -v n="$name" '$2==n && $3==1 {print $1; exit}')"
  if [ -n "$existing_id" ]; then
    echo "Session '$name' is already running (${existing_id}) — attaching instead."
    eval "$(backend_attach_cmd "$existing_id")"
    return
  fi

  cd "$dir" || return 1

  local resume_cmd="claude --continue"
  [ "$fe" = "codex" ] && resume_cmd="$(harness_codex_cmd "$name" "$SN_CODEX_MODEL" "$SN_CODEX_EFFORT" resume --last)"

  local backend_id
  backend_id="$(backend_start "$name" "$resume_cmd")"
  if [ -z "$backend_id" ]; then
    echo "sls: failed to start backend session '$name'" >&2
    return 1
  fi

  eval "$(backend_attach_cmd "$backend_id")"
}

# _sls_index_transcripts: populates $_sls_tfiles with every top-level
# Claude Code transcript path (excludes subagents/*.jsonl -- those live one
# level deeper), most recently modified first. Computed once per `sls`
# call so _sls_transcript_for_cwd can scan the same in-memory list for
# every live session instead of re-walking the directory each time.
_sls_index_transcripts() {
  _sls_tfiles=()
  local path
  while IFS= read -r path; do
    _sls_tfiles+=("$path")
  done < <(find "$HOME/.claude/projects" -maxdepth 2 -name '*.jsonl' -printf '%T@\t%p\n' 2>/dev/null \
    | sort -t $'\t' -k1,1nr | cut -f2)
}

# _sls_transcript_for_cwd <cwd>: path to the transcript whose own recorded
# cwd (first match wins -- every line carries it, so -m1 is cheap and
# doesn't require reading the whole file) equals $cwd exactly, preferring
# the most recently modified one if more than one dir shares that cwd.
# Requires _sls_index_transcripts to have populated $_sls_tfiles already.
_sls_transcript_for_cwd() {
  local target="$1" path cwd
  for path in "${_sls_tfiles[@]}"; do
    cwd=$(command grep -m1 -o '"cwd":"[^"]*"' "$path" 2>/dev/null | cut -d'"' -f4)
    [ "$cwd" = "$target" ] && { printf '%s\n' "$path"; return; }
  done
}

# _sls_session_state <cwd>: "idle" if the transcript's last entry is the
# turn_duration marker Claude Code appends once a turn completes cleanly
# (nothing outstanding -- sitting at the prompt, ready for new
# instructions); "waiting" if the last entry is mid-turn instead (a
# tool_use with no result yet), which covers a tool still running, a
# permission prompt, and an unanswered AskUserQuestion/ExitPlanMode alike
# -- the transcript alone can't tell those apart, only that the turn
# hasn't concluded. "unknown" if the cwd or its transcript can't be
# resolved yet (session just started, nothing written).
_sls_session_state() {
  local cwd="$1"
  [ -z "$cwd" ] && { echo "unknown"; return; }
  local transcript
  transcript=$(_sls_transcript_for_cwd "$cwd")
  [ -z "$transcript" ] && { echo "unknown"; return; }
  if command tail -n1 "$transcript" 2>/dev/null | command grep -q '"subtype":"turn_duration"'; then
    echo "idle"
  else
    echo "waiting"
  fi
}

# sls [all]: lists live screen sessions straight from `screen -ls` (no
# manifest involved) and attaches on pick -- using `-d -r` instead of
# plain `-r` when the row is already Attached elsewhere, so taking it over
# never just errors out. By default only captains ("[Captain]_*") and Coach ("[Coach]_*") are
# shown, with a trailing "list all" entry; `sls all` (or that entry) shows
# every session. If no captains are live it shows everything. A last entry
# always drops into the Claude Code session-history fallback (see
# _sls_resume_from_history), which also runs when nothing is live at all.
#
# SLS_HIDE="a,b c" leaves those exact session names (case-sensitive,
# comma- or whitespace-separated) out of every listing, as if they weren't
# running; numbering and the live count are of what's shown. Meant for
# screen captures. A name containing a space can't be listed in it.
# Top-tier sessions shown by default: captains, plus Coach (Brandon 11-29:
# Coach is his single screen, outside the captain list).
_sls_is_top() { [[ "$1" == "[Captain]_"* || "$1" == "[Coach]_"* || "$1" == "(Captain)_"* || "$1" == "(Coach)_"* ]]; }

# _sls_name_fe <name> -> claude | codex | "" from the bracket notation.
_sls_name_fe() {
  case "$1" in
    \[*\]*) echo claude ;;
    \(*\)*) echo codex ;;
  esac
}

sls() {
  local show_all=0
  [ "${1:-}" = "all" ] && show_all=1

  local -A hidden=()
  local -a hide_list=()
  local h
  IFS=$', \t\n' read -r -a hide_list <<< "${SLS_HIDE:-}"
  for h in "${hide_list[@]}"; do [ -n "$h" ] && hidden["$h"]=1; done

  local -a all_ids=() all_names=() all_attacheds=()
  local n=0 captains=0
  while IFS=$'\t' read -r id name alive attached; do
    [ "$alive" = "1" ] || continue
    [ -n "${hidden[$name]:-}" ] && continue
    all_ids[$n]="$id"
    all_names[$n]="$name"
    all_attacheds[$n]="$attached"
    _sls_is_top "$name" && captains=$((captains + 1))
    n=$((n + 1))
  done < <(backend_list)

  if [ "$n" -eq 0 ]; then
    _sls_resume_from_history
    return
  fi
  [ "$captains" -eq 0 ] && show_all=1

  local -a _sls_tfiles=()
  _sls_index_transcripts

  local -A _sls_cwd_of=()
  local _sls_id _sls_cwd
  while IFS=$'\t' read -r _sls_id _sls_cwd; do
    _sls_cwd_of["$_sls_id"]="$_sls_cwd"
  done < <(printf '%s\n' "${all_ids[@]}" | backend_cwd_bulk)

  # Front-end, state, model, effort, live subagents, context, last active --
  # one read-only pass by lib/sls_info.py. Without python3 the old
  # transcript-tail state is used and the other columns show "-".
  local -A _sls_info=()
  if command -v python3 >/dev/null 2>&1; then
    local _i_id _i_rest
    while IFS=$'\t' read -r _i_id _i_rest; do
      _sls_info["$_i_id"]="$_i_rest"
    done < <(python3 -I "$SCOOT_TERM_AGENT_DIR/lib/sls_info.py" "${all_ids[@]}" 2>/dev/null)
  fi

  while :; do
    local -a ids=() names=() attacheds=()
    local i=0 k=0
    while [ "$k" -lt "$n" ]; do
      if [ "$show_all" = "1" ] || _sls_is_top "${all_names[$k]}"; then
        ids[$i]="${all_ids[$k]}"
        names[$i]="${all_names[$k]}"
        attacheds[$i]="${all_attacheds[$k]}"
        i=$((i + 1))
      fi
      k=$((k + 1))
    done

    echo ""
    printf '%-5s %-30s %-9s %-8s %-13s %-7s %4s %6s %6s\n' \
      "" "Name" "Status" "State" "Model" "Effort" "Sub" "Ctx" "Last"
    local j=0 mismatch=0
    while [ "$j" -lt "$i" ]; do
      local label="Detached"
      [ "${attacheds[$j]}" = "1" ] && label="Attached"
      local fe="-" state="-" model="-" effort="-" sub="-" ctx="-" last="-"
      local info="${_sls_info[${ids[$j]}]:-}"
      [ -n "$info" ] && IFS=$'\t' read -r fe state model effort sub ctx last <<< "$info"
      if [ "$state" = "-" ] && [ "$fe" != "codex" ]; then
        state=$(_sls_session_state "${_sls_cwd_of[${ids[$j]}]:-}")
      fi
      local shown="${names[$j]}" want
      want="$(_sls_name_fe "$shown")"
      if [ -n "$want" ] && [ "$fe" != "-" ] && [ "$want" != "$fe" ]; then
        shown="$shown *"
        mismatch=1
      fi
      printf '[%2d] %-30s %-9s %-8s %-13s %-7s %4s %6s %6s\n' "$j" "$shown" "$label" \
        "$state" "$model" "$effort" "$sub" "$ctx" "$last"
      j=$((j + 1))
    done
    [ "$mismatch" = "1" ] && echo "     * brackets don't match the front-end running: [..] = Claude Code, (..) = Codex"

    local opt_all=-1 opt_hist="$i"
    if [ "$show_all" = "0" ]; then
      opt_all="$i"
      opt_hist=$((i + 1))
      printf '[%2d] list all sessions (%d live)...\n' "$opt_all" "$n"
    fi
    printf '[%2d] Claude Code session history...\n' "$opt_hist"
    echo ""

    local choice
    read -r -p "Attach to # (Enter to skip): " choice
    [ -z "$choice" ] && return
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -gt "$opt_hist" ]; then
      echo "sls: invalid choice" >&2
      return
    fi
    if [ "$choice" -eq "$opt_all" ]; then
      show_all=1
      continue
    fi
    if [ "$choice" -eq "$opt_hist" ]; then
      _sls_resume_from_history
      return
    fi

    if [ "${attacheds[$choice]}" = "1" ]; then
      command screen -d -r "${ids[$choice]}"
    else
      eval "$(backend_attach_cmd "${ids[$choice]}")"
    fi
    return
  done
}

# st [message]: sets the current session's status (shown by the
# Windows-side aggregator). Must be run from inside a running session --
# uses $STY (screen's own session-id env var) to find it.
st() {
  if [ -z "$STY" ]; then
    echo "st: not running inside a scoot-term session" >&2
    return 1
  fi
  local msg="$*"
  if [ -z "$msg" ]; then
    read -r -p "Status: " msg
  fi
  manifest_set_status "$STY" "$msg"
}
