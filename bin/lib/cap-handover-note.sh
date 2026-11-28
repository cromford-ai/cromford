#!/bin/bash
# bin/lib/cap-handover-note.sh — the hand-over note of a soft-capped pool round
# (BH-9778 item 3). Sourced by bin/lib/pool-stage.sh; ps_cap_fire puts
# `chn_note "$BUILD"` into brief.md after the cap signature and before the
# last pipeline lines, so the hub's byte cut (POOL_CAP_BRIEF_BYTES) drops
# pipeline lines first. The next round's EXECUTE prompt reads the brief
# (bin/lib/rb/execute.sh, RB_CAP_BRIEF_FILE).
#
#   chn_note <build-dir>       prints the note (rc 0 always):
#     Hand-over note (what this round ran):
#     Last command: <cmd> (<n>s, ok | exit <n> | running at the cap)
#     Running at the cap: <cmd> (<n>s)      or  Running at the cap: nothing
#     Finished suites:
#     - <cmd> — pass (<n>s)  |  - <cmd> — fail (exit <n>, <n>s)
#     - impact-gate: done <suite> rc=<n>    (from $BUILD/harness-suite*.txt)
#     - … <n> more not listed               (past POOL_CAP_BRIEF_SUITES_MAX)
#   With no transcript the first three lines are the one line
#   `Agent transcript: not found on this machine`.
#   chn_transcript <build-dir> the transcript (jsonl) of the newest
#                              $BUILD/*-run.txt.session; rc 1 when none is on
#                              this machine. The search is ecb_resume_sid's:
#                              <cfg>/projects, then ~/.claude/projects.
#   chn_is_suite <command>     rc 0 when one segment of the command runs a suite
#                              (bash tests/…sh, tests/…sh, bin/test-impact-gate.sh,
#                              npm test, vitest, pytest).
#
# Knobs: lib cap-handover-note (catalog/lanes.d/_lib.cap-handover-note.json),
# POOL_CAP_BRIEF_SUITES_MAX and POOL_CAP_BRIEF_CMD_CHARS. CHN_NOW pins the
# clock for the suites. Never exits.
# shellcheck shell=bash

chn_transcript() {
  local b="${1:-}" f newest="" sid="" cfg="" d j
  for f in "$b"/*-run.txt.session; do
    [ -s "$f" ] || continue
    if [ -z "$newest" ] || [ "$f" -nt "$newest" ]; then newest="$f"; fi
  done
  [ -n "$newest" ] || return 1
  IFS=$'\t' read -r sid cfg < "$newest" 2>/dev/null
  case "$sid" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$cfg" in /*) ;; *) cfg="" ;; esac
  for d in ${cfg:+"$cfg/projects"} "${CLAUDE_PROJECTS_DIR:-${HOME:-/nonexistent}/.claude/projects}"; do
    j=$(find "$d" -maxdepth 2 -name "$sid.jsonl" -print -quit 2>/dev/null)
    [ -n "$j" ] && [ -s "$j" ] && { printf '%s\n' "$j"; return 0; }
  done
  return 1
}

chn_is_suite() {
  local c="${1:-}" seg
  local -a segs
  c=${c//$'\n'/;}; c=${c//&&/;}; c=${c//||/;}; c=${c//|/;}
  IFS=';' read -ra segs <<< "$c"
  for seg in "${segs[@]}"; do
    seg="${seg#"${seg%%[![:space:]]*}"}"
    while [[ $seg =~ ^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+(.*)$ ]]; do seg=${BASH_REMATCH[1]}; done
    [[ $seg =~ ^timeout[[:space:]]+[0-9]+[smhd]?[[:space:]]+(.*)$ ]] && seg=${BASH_REMATCH[1]}
    [[ $seg =~ ^(bash|sh)[[:space:]]+([^[:space:]]*/)?tests/[^[:space:]]*\.sh ]] && return 0
    [[ $seg =~ ^(\./)?tests/[^[:space:]]*\.sh ]] && return 0
    [[ $seg =~ ^([^[:space:]]*/)?bin/test-impact-gate\.sh ]] && return 0
    [[ $seg =~ ^npm[[:space:]]+(run[[:space:]]+)?test([[:space:]]|$) ]] && return 0
    [[ $seg =~ ^(npx[[:space:]]+)?vitest([[:space:]]|$) ]] && return 0
    [[ $seg =~ ^(python3?[[:space:]]+-m[[:space:]]+)?pytest([[:space:]]|$) ]] && return 0
  done
  return 1
}

# _chn_rows <transcript> <now> -> TSV `<done|run> <cmd> <elapsed-s|-1> <ok|exit N|>`,
# one row per Bash tool call, in transcript order.
_chn_rows() {
  jq -rn --argjson now "$2" '
    def ts: (.timestamp // "") | sub("\\.[0-9]+Z$"; "Z") | (try fromdateiso8601 catch null);
    def txt: if type == "string" then . elif type == "array" then (map(.text? // "") | join(" ")) else "" end;
    reduce (inputs | select(type == "object")) as $e ({u: [], r: {}};
      ($e | ts) as $t
      | if $e.type == "assistant" then
          reduce ([$e.message.content[]? | select(type == "object" and .type == "tool_use" and .name == "Bash")][]) as $c (.;
            .u += [{id: $c.id, cmd: ($c.input.command // "" | tostring), t: $t}])
        elif $e.type == "user" then
          reduce ([$e.message.content[]? | select(type == "object" and .type == "tool_result")][]) as $c (.;
            .r[($c.tool_use_id // "")] = {t: $t, err: ($c.is_error == true), x: (($c.content | txt)[0:200])})
        else . end)
    | .r as $r
    | .u[]
    | . as $u | ($r[$u.id] // null) as $res
    | if $res == null then
        ["run", $u.cmd, (if $u.t != null then ($now - $u.t) else -1 end), ""]
      else
        ["done", $u.cmd, (if $u.t != null and $res.t != null then ($res.t - $u.t) else -1 end),
         (if $res.err then "exit " + (($res.x | try capture("^Exit code (?<c>[0-9]+)").c catch null) // "?") else "ok" end)]
      end
    | [.[0], (.[1] | gsub("[\\t\\n\\r]+"; " ")), (.[2] | floor | tostring), .[3]] | @tsv' "$1" 2>/dev/null
}

_chn_cut() { local s="$1"; [ "${#s}" -le "$2" ] || s="${s:0:$2}…"; printf '%s' "$s"; }
_chn_secs() { [ "${1:-}" = -1 ] && printf '?s' || printf '%ss' "$1"; }

chn_note() {
  local b="${1:-}" max chars now j rows kind cmd el st last="" running="" n=0 more=0 f l
  local -a suites=()
  if [ "${LANE_GATE_DISABLE:-0}" != 1 ]; then
    command -v lib_env_apply >/dev/null 2>&1 || . "$HARNESS/bin/lib/lane-gate.sh" 2>/dev/null || true
    command -v lib_env_apply >/dev/null 2>&1 && lib_env_apply cap-handover-note || true
  fi
  # 12 and 160 are the documented fallbacks of rows lib.cap-handover-note.*.
  max="${POOL_CAP_BRIEF_SUITES_MAX:-12}"; [[ "$max" =~ ^[0-9]+$ ]] || max=12
  chars="${POOL_CAP_BRIEF_CMD_CHARS:-160}"; [[ "$chars" =~ ^[0-9]+$ ]] && [ "$chars" -ge 1 ] || chars=160
  now="${CHN_NOW:-$(date +%s)}"
  echo "Hand-over note (what this round ran):"
  if j=$(chn_transcript "$b") && command -v jq >/dev/null 2>&1; then
    rows=$(_chn_rows "$j" "$now")
    while IFS=$'\t' read -r kind cmd el st; do
      [ -n "$kind" ] || continue
      cmd=$(_chn_cut "$cmd" "$chars")
      if [ "$kind" = run ]; then
        last="$cmd ($(_chn_secs "$el"), running at the cap)"; running="$cmd ($(_chn_secs "$el"))"
      else
        last="$cmd ($(_chn_secs "$el"), $st)"
        if chn_is_suite "$cmd"; then
          if [ "$st" = ok ]; then suites+=("- $cmd — pass ($(_chn_secs "$el"))")
          else suites+=("- $cmd — fail ($st, $(_chn_secs "$el"))"); fi
        fi
      fi
    done <<< "$rows"
    echo "Last command: ${last:-none recorded}"
    echo "Running at the cap: ${running:-nothing}"
  else
    echo "Agent transcript: not found on this machine"
  fi
  for f in "$b"/harness-suite*.txt; do
    [ -f "$f" ] || continue
    while IFS= read -r l; do suites+=("- $(_chn_cut "$l" "$chars")"); done < <(grep -E '^impact-gate: done [^ ]+ rc=[0-9]+' "$f" 2>/dev/null)
  done
  echo "Finished suites:"
  [ "${#suites[@]}" -gt 0 ] || echo "- none recorded"
  for l in "${suites[@]}"; do
    if [ "$n" -lt "$max" ]; then echo "$l"; n=$((n + 1)); else more=$((more + 1)); fi
  done
  [ "$more" = 0 ] || echo "- … $more more not listed"
  return 0
}
