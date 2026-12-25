#!/usr/bin/env bash
# Which agent harness a session runs: Claude Code or Codex.
#
# One place for the label, the picker, and the exact Codex launch command, so
# sn, the history resume in sls, and scoot-rim's restore plan all start Codex
# the same way.
#
# "Harness" is the working name for this choice (it was "front-end" before).
# It is not settled yet; change SN_HARNESS_LABEL here (or in the environment)
# and every prompt and message follows.

SN_HARNESS_LABEL="${SN_HARNESS_LABEL:-Harness}"

# Codex defaults, set here and NOT in ~/.codex/config.toml, so other uses of
# Codex on this host keep their own defaults. Override per session with
# `sn codex -m MODEL -e EFFORT`, or per shell with these variables.
SN_CODEX_MODEL="${SN_CODEX_MODEL:-gpt-6-sol}"
SN_CODEX_EFFORT="${SN_CODEX_EFFORT:-xhigh}"

# harness_label <claude|codex> -> display name
harness_label() {
  case "$1" in
    claude) echo "Claude Code" ;;
    codex) echo "Codex" ;;
    *) echo "$1" ;;
  esac
}

# harness_pick -> prints claude or codex. Enter picks Claude Code.
# Prompts on stderr so the answer is the only thing on stdout.
harness_pick() {
  local ans
  printf '%s: 1. Claude Code, 2. Codex [1]: ' "$SN_HARNESS_LABEL" >&2
  read -r ans
  case "${ans:-1}" in
    1|c|claude|"Claude Code") echo claude ;;
    2|x|codex|Codex) echo codex ;;
    *) echo "sn: no such ${SN_HARNESS_LABEL,,} '$ans'" >&2; return 1 ;;
  esac
}

# harness_title_cmd <name> -> shell snippet that sets the terminal title.
# screen passes it on to the outer terminal (see ~/.screenrc's termcapinfo
# line), the same route Claude Code's --name title takes.
harness_title_cmd() {
  printf "printf '\\\\033]0;%%s\\\\007' %q; " "$1"
}

# harness_codex_cmd <name> <model> <effort> [extra args...] -> the full command
# line to type into a fresh screen window for Codex.
#   - sets the tab title to the session name first;
#   - tui.terminal_title=[] stops Codex from replacing that title with its own
#     (project name + activity spinner by default);
#   - model and effort are passed explicitly, so ~/.codex/config.toml's own
#     defaults never apply to an sn session.
# The context window is NOT passed: config.toml's model_context_window still
# applies (see README, "Codex sessions").
harness_codex_cmd() {
  local name="$1" model="$2" effort="$3"; shift 3
  # $SN_CODEX_CMD's first word is the program; the rest are options. They go
  # AFTER any subcommand: `codex <opts> resume ...` silently ignores the -c
  # overrides given before `resume` (seen live with 0.154), so resume would
  # bring back the trust and update prompts.
  local base="${SN_CODEX_CMD:-codex}" prog rest="" cmd
  prog="${base%% *}"
  [ "$prog" != "$base" ] && rest="${base#* }"
  cmd="$(harness_title_cmd "$name")$prog"
  [ "$#" -gt 0 ] && cmd="$cmd $(printf '%q ' "$@")"
  cmd="${cmd% }"
  [ -n "$rest" ] && cmd="$cmd $rest"
  cmd="$cmd -m $(printf '%q' "$model")"
  cmd="$cmd -c $(printf '%q' "model_reasoning_effort=\"$effort\"")"
  cmd="$cmd -c $(printf '%q' 'tui.terminal_title=[]')"
  printf '%s\n' "$cmd"
}
