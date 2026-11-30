#!/bin/bash
# shellcheck shell=bash
# bin/lib/mc/rerun-gate.sh — BH-10008: may the fleet re-run this failed
# workflow run on its head? Sourced, never run. Deterministic: one jobs read,
# one jq rule, one once-claim. No LLM.
#
# THE INCIDENT (CI audit 2026-11-10..24). The fleet re-ran failed runs on the
# SAME head when nothing could change there. cromford: 52 of 64 failed
# ordinary-PR "Harness CI" runs were re-run, 185 extra attempts, 0 went green.
# PR #8979 run 42860361609 was re-run 31 times in 12 days on head aafe51ff, red
# every time on the fast always-lints step. project-2: 31 re-runs, all red
# again. project-3: 12 re-runs of deterministic failures.
#
# THE CLASSES of a failed run (crg_classify):
#   deterministic  a failed step matches CRG_DET_STEP_RE (lint, rules, ratchet,
#                  test, typecheck, build, ...) and is not an infra step. It
#                  cannot change on the same head: ZERO re-runs.
#   infra          every failed job timed out, was cancelled, failed with no
#                  failed step, or failed only on runner or setup steps
#                  (CRG_INFRA_STEP_RE: `infra: ...` (BH-2165), Set up job,
#                  checkout, setup-<tool>, cache, service containers, docker
#                  login or pull); or no job failed at all, which is also a
#                  startup_failure run with 0 jobs. ONE re-run per (run, head):
#                  a 0-job run carries no run_attempt, so the once-claim is
#                  what stops its second re-run (project-6: 245 extra
#                  attempts on startup_failure runs, up to 50 per run).
#   unknown        the rule cannot place it: a failed step that matches
#                  neither list, a truncated jobs list, or a jobs read that did
#                  not answer. Treated as infra: ONE re-run, then stop.
#   known-flake    only when the CALLER passes `known-flake:<names>` (the flake
#                  ledger, bin/lib/flaky.sh, names every failing test as a flake
#                  on other heads). Visible in the log line. ONE re-run.
#   main-red       only when the CALLER passes `main-red:<workflow>` (the
#                  BH-9425 excuse gate: the default branch failed the same
#                  workflow at that time). A deterministic red becomes main-red.
#                  ONE re-run, under the same once-claim.
#   artifact       a failed step downloads or unpacks the artifact an earlier
#                  job made (CRG_ARTIFACT_STEP_RE: "Unpack the build",
#                  actions/download-artifact, ...). An expired artifact never
#                  comes back, so a re-run of the failed jobs cannot pass
#                  (project-6 run 44899429399: 34 re-runs, all red): ZERO
#                  re-runs, and the reason says the artifact is gone.
#   other-head     the run is not on this head: refused.
#   once           the run is already past attempt 1 (any layer re-ran it:
#                  this lane, another lane, a person): refused.
#
# ONE RE-RUN PER (run, head), ACROSS EVERY LANE. Two guards: GitHub's own
# run_attempt (a run at attempt 2+ was re-run by somebody, so no lane that asks
# this gate re-runs it again), and the `ledgers` row kind=ci_rerun,
# key=<slug>#<run>@<head>, claimed BEFORE the POST (compare-and-set, so two
# lanes in one tick cannot both win). When the jobs worker does not answer the
# claim, every lane falls back to ONE shared file,
# <root>/state/ci-rerun-gate/once.txt (CRG_ONCE_FILE overrides), kept for
# CRG_ONCE_KEEP_DAYS. No new table. A POST that fails after the claim gives the
# claim back (crg_release): the one re-run was not used.
#
# EMERGENCY OFF, per repo: the settings row ci_rerun_gate.mode.<owner>/<repo>
# (then ci_rerun_gate.mode, seeded `on`) set to `off` lets the gate allow any
# failed run once (class gate-off), as before BH-10008.
#
# STRANDED: a run already re-run once that failed again as infra or unknown
# sets CRG_STRANDED=1; the callers alert on it (nothing else re-runs it).
#
# NOT IMMEDIATE. An allowed re-run waits CRG_RERUN_DELAY_S plus a spread of
# (run id mod CRG_RERUN_SPREAD_S) seconds after the run's last job completed.
# Before that crg_check answers rc 2 (class wait): nothing is claimed, nothing
# is spent, and the caller's NEXT TICK asks again. No sleep in a lane.
# CRG_RERUN_DELAY_S, CRG_RERUN_SPREAD_S, CRG_INFRA_STEP_RE, CRG_DET_STEP_RE and
# CRG_ONCE_KEEP_DAYS are registry knobs (catalog/lanes.d/blocked-resolver.knobs.d/
# and merge-conductor.knobs.d/); the values in this file are their documented
# code fallbacks. A delay or spread of 0 turns the wait off.
#
# THE RECORD. Every decision writes one line to <root>/logs/ci-rerun-gate.log
# (root is ${HARNESS:-${H:-}}; no root, no file): time, verdict, repo, run id,
# head, caller, class, attempt, reason. CRG_WHY carries the reason for the
# caller's own log.
#
# crg_check <owner/repo> <run-id> <head-sha> [caller] [known-flake:<names>|main-red:<workflow>]
#   rc 0  allowed: the once-claim is taken; send the re-run now.
#   rc 1  refused: send nothing, now or later on this head.
#   rc 2  wait: not yet; nothing claimed; ask again on the next tick.
#   Sets CRG_CLASS, CRG_WHY, CRG_ATTEMPT, CRG_STRANDED.
# crg_release <owner/repo> <run-id> <head> [caller] — give the claim back after
#   a failed POST.
# crg_classify <jobs-json-file> <head-sha> [now-epoch] [run-id] — the pure rule
#   (no network): prints "<class>\t<attempt>\t<why>".

CRG_INFRA_STEP_RE_DEFAULT='^(infra:|set up job$|set up runner|initialize containers$|stop containers$|complete job$|post |run actions/(checkout|setup-[a-z0-9-]+|cache|download-artifact)@|checkout( |$)|check out |(set ?up|setup|install) (node|node\.js|python|go|java|jdk|pnpm|bun|deno|ruby|uv|docker buildx|buildx|qemu)( |$)|(restore |save )?cache( |$)|docker (login|pull)|log ?in to |pull (the )?(ci )?image)'
CRG_ARTIFACT_STEP_RE_DEFAULT='(download|unpack|extract|restore|fetch)[^a-z]+(the |an |a )?(build|artifact|artifacts|bundle|dist)|actions/download-artifact'
CRG_DET_STEP_RE_DEFAULT='(lint|rules|ratchet|test|spec|typecheck|type-check|tsc|build|compile|shellcheck|eslint|prettier|format|vitest|jest|pytest|playwright|e2e|cypress|check|verify|audit|plan-diff|closure|determinism|schema|migrat|syntax|bash -n|render)'

crg_classify() {
  local f="${1:-}" head="${2:-}" now="${3:-0}" rid="${4:-0}"
  local ire="${CRG_INFRA_STEP_RE:-$CRG_INFRA_STEP_RE_DEFAULT}" dre="${CRG_DET_STEP_RE:-$CRG_DET_STEP_RE_DEFAULT}" are="${CRG_ARTIFACT_STEP_RE:-$CRG_ARTIFACT_STEP_RE_DEFAULT}"
  local d="${CRG_RERUN_DELAY_S:-60}" s="${CRG_RERUN_SPREAD_S:-120}"   # fallbacks of the registry knobs
  case "$d" in ''|*[!0-9]*) d=60 ;; esac; case "$s" in ''|*[!0-9]*) s=120 ;; esac
  case "$now" in ''|*[!0-9]*) now=0 ;; esac; case "$rid" in ''|*[!0-9]*) rid=0 ;; esac
  [ -s "$f" ] || { printf 'unknown\t1\tthe jobs read returned nothing\n'; return 0; }
  jq -r --arg ire "$ire" --arg dre "$dre" --arg are "$are" --arg head "$head" \
        --argjson now "$now" --argjson rid "$rid" --argjson d "$d" --argjson s "$s" '
    def att: ([.jobs[]? | .run_attempt // 1] | max // 1);
    def stepclass: if test($are; "i") then "artifact" elif test($ire; "i") then "infra" elif test($dre; "i") then "det" else "unknown" end;
    if (type != "object") or ((.jobs | type) != "array") then "unknown\t1\tthe jobs read is not a jobs list"
    elif ([.jobs[] | .head_sha // empty | select(startswith($head) | not)] | length) > 0 then
      "other-head\t\(att)\tthe run is on \([.jobs[] | .head_sha // empty][0][0:8]), not head \($head[0:8])"
    else
      [ .jobs[] | select(.conclusion == "failure" or .conclusion == "timed_out"
                         or .conclusion == "cancelled" or .conclusion == "startup_failure")
        | . as $j
        | [ (.steps // [])[] | select(.conclusion == "failure") | (.name // "") ] as $fs
        | if $j.conclusion == "timed_out" then {c: "infra", why: "\($j.name): timed out"}
          elif $j.conclusion == "cancelled" then {c: "infra", why: "\($j.name): cancelled"}
          elif ($fs | length) == 0 then {c: "infra", why: "\($j.name): no failed step"}
          elif any($fs[]; stepclass == "artifact") then
            {c: "artifact", why: "\($j.name): \([$fs[] | select(stepclass == "artifact")] | join("; "))"}
          elif any($fs[]; stepclass == "det") then
            {c: "det", why: "\($j.name): \([$fs[] | select(stepclass == "det")] | join("; "))"}
          elif any($fs[]; stepclass == "unknown") then
            {c: "unknown", why: "\($j.name): unclassified step \([$fs[] | select(stepclass == "unknown")] | join("; "))"}
          else {c: "infra", why: "\($j.name): infra step \($fs | join("; "))"}
          end ] as $f
      | ([.jobs[] | .completed_at // empty | fromdateiso8601] | max // 0) as $done
      | ($d + (if $s > 0 then $rid % $s else 0 end)) as $wait
      | (if ($f | length) == 0 then ["infra", "no job failed"]
         elif any($f[]; .c == "det") then
           ["deterministic", "\([$f[] | select(.c == "det") | .why] | join(", ")) cannot change on the same head"]
         elif any($f[]; .c == "artifact") then
           ["artifact", "\([$f[] | select(.c == "artifact") | .why] | join(", ")): the artifact an earlier job made is gone or unreadable (an expired artifact never comes back), so a re-run of the failed jobs cannot pass; push a new head or re-run the whole workflow by hand"]
         elif any($f[]; .c == "unknown") then ["unknown", ([$f[].why] | join(", "))]
         else ["infra", ([$f[].why] | join(", "))] end) as $r
      | if att > 1 then "once\t\(att)\tthe run is already at attempt \(att); it failed again as \($r[0]) (\($r[1]))"
        elif (.total_count | type) == "number" and .total_count > (.jobs | length) and $r[0] != "deterministic" and $r[0] != "artifact" then
          "unknown\t1\tthe jobs list is truncated (\(.jobs | length) of \(.total_count))"
        elif $r[0] != "deterministic" and $r[0] != "artifact" and $now > 0 and $done > 0 and ($now - $done) < $wait then
          "wait\t1\t\($r[0]) (\($r[1])); its last job ended \($now - $done)s ago, the re-run waits \($wait)s"
        else "\($r[0])\t1\t\($r[1])" end
    end' "$f" 2>/dev/null || printf 'unknown\t1\tthe jobs read is not JSON\n'
}

# _crg_root — the harness root, or nothing (no path from an empty root, BH-2613).
_crg_root() { printf '%s' "${HARNESS:-${H:-}}"; }

# _crg_note <verdict> <slug> <run> <head> <caller> — the one record line.
_crg_note() {
  local root; root=$(_crg_root)
  [ -n "$root" ] && [ -d "$root/logs" ] || return 0
  printf '%s ci-rerun-gate %s repo=%s run=%s head=%s caller=%s class=%s attempt=%s: %s\n' \
    "$(date -u +%FT%TZ)" "$1" "$2" "$3" "${4:0:12}" "${5:--}" "${CRG_CLASS:-?}" "${CRG_ATTEMPT:-?}" "${CRG_WHY:-}" \
    >> "$root/logs/ci-rerun-gate.log" 2>/dev/null
  return 0
}

# _crg_once_file — the one fallback store every lane shares, or nothing.
_crg_once_file() {
  local root; root=$(_crg_root)
  if [ -n "${CRG_ONCE_FILE:-}" ]; then printf '%s' "$CRG_ONCE_FILE"
  elif [ -n "$root" ]; then printf '%s' "$root/state/ci-rerun-gate/once.txt"; fi
}

# _crg_claim <slug> <run> <head> — rc 0 claimed, rc 1 already claimed, rc 2 no ledger at all.
#   The ledger row first; when the jobs worker does not answer, a line
#   `<epoch> <key>` in the shared once file. Retention: lines older than
#   CRG_ONCE_KEEP_DAYS (registry knob, fallback 14) are dropped on each write;
#   by then GitHub's run_attempt already refuses a second re-run.
_crg_claim() {
  local key="$1#$2@$3" rc=1 once keep now
  if command -v job_ledger_claim >/dev/null 2>&1; then
    job_ledger_claim ci_rerun "$key" requested 0 requested >/dev/null 2>&1 </dev/null; rc=$?
    case "$rc" in 0) return 0 ;; 3) return 1 ;; esac
  fi
  once=$(_crg_once_file); [ -n "$once" ] || return 2
  mkdir -p "${once%/*}" 2>/dev/null || return 2
  keep="${CRG_ONCE_KEEP_DAYS:-14}"; case "$keep" in ''|*[!0-9]*) keep=14 ;; esac   # fallback of the registry knob
  now=$(date -u +%s)
  # ONE CRITICAL SECTION. merge-conductor runs one background worker per PR and
  # every subshell has the parent's $$, so a check-then-rewrite on a
  # "$once.tmp.$$" name lost claims and refused runs (batch 45671231881). The
  # check, the rewrite and the rename hold "$once.lock" (fd 8, opened by the
  # subshell only, so a caller's fd 9 PR lock is untouched), and the temp file
  # is mktemp's. A lock not had in 10 s claims nothing (rc 2): no re-run beats
  # a second one. No flock (a Mac) = no lock, a unique temp file still.
  : >> "$once.lock" 2>/dev/null || return 2
  ( if command -v flock >/dev/null 2>&1; then flock -w 10 8 2>/dev/null || exit 2; fi
    awk -v k="$key" '$2 == k { f = 1 } END { exit !f }' "$once" 2>/dev/null && exit 1
    tf=$(mktemp "$once.tmp.XXXXXX" 2>/dev/null) || exit 2
    { awk -v c="$(( now - keep * 86400 ))" '$1 + 0 >= c' "$once" 2>/dev/null; printf '%s %s\n' "$now" "$key"; } > "$tf" \
      && mv -f "$tf" "$once" 2>/dev/null || { rm -f "$tf"; exit 2; }
    exit 0 ) 8>>"$once.lock"
}

# crg_release <owner/repo> <run-id> <head> — the POST after an allowed check
#   failed (HTTP 403, 5xx, network): the one re-run was NOT used, so the claim
#   is given back and the next tick may ask again. The ledger row goes to
#   `released` (not terminal, so the next claim takes it); the file line goes.
crg_release() {
  local key="$1#$2@$3" once
  command -v job_ledger_put >/dev/null 2>&1 && job_ledger_put ci_rerun "$key" released "the re-run POST failed" >/dev/null 2>&1 </dev/null
  once=$(_crg_once_file)
  if [ -n "$once" ] && [ -f "$once" ] && : >> "$once.lock" 2>/dev/null; then
    # Under the claim's lock and with a mktemp name, for _crg_claim's reason.
    ( if command -v flock >/dev/null 2>&1; then flock -w 10 8 2>/dev/null || exit 2; fi
      tf=$(mktemp "$once.tmp.XXXXXX" 2>/dev/null) || exit 2
      awk -v k="$key" '$2 != k' "$once" > "$tf" 2>/dev/null && mv -f "$tf" "$once" 2>/dev/null || rm -f "$tf"
    ) 8>>"$once.lock"
  fi
  CRG_CLASS=released; CRG_WHY="the re-run POST failed; the claim is given back"
  _crg_note released "$1" "$2" "$3" "${4:-}"
  return 0
}

# _crg_mode <owner/repo> — on | off. The settings row ci_rerun_gate.mode.<repo>,
#   then ci_rerun_gate.mode (seed: on), then on. off is the emergency switch:
#   the gate allows any failed run once (the once-claim still holds).
_crg_mode() {
  local v=""
  if command -v setting_get >/dev/null 2>&1; then
    v=$(setting_get "ci_rerun_gate.mode.$1" 2>/dev/null) || v=$(setting_get ci_rerun_gate.mode 2>/dev/null) || v=""
  fi
  case "$(printf '%s' "$v" | tr 'A-Z' 'a-z' | tr -d '[:space:]')" in off) echo off ;; *) echo on ;; esac
}

crg_check() {
  local slug="${1:-}" id="${2:-}" head="${3:-}" who="${4:-}" hint="${5:-}" t="" rc=0 line
  CRG_CLASS=""; CRG_WHY=""; CRG_ATTEMPT=""; CRG_STRANDED=0
  if ! [[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || ! [[ "$id" =~ ^[0-9]+$ ]] || ! [[ "$head" =~ ^[0-9a-f]{7,40}$ ]]; then
    CRG_CLASS=bad-args; CRG_WHY="not a repo, a run id and a head sha ('$slug', '$id', '${head:0:12}')"
    _crg_note refused "$slug" "$id" "$head" "$who"; return 1
  fi
  if command -v gh_rest >/dev/null 2>&1 && t=$(mktemp "${TMPDIR:-/tmp}/crg.XXXXXX"); then
    gh_rest GET "repos/$slug/actions/runs/$id/jobs?filter=latest&per_page=100" > "$t" 2>/dev/null || rc=$?
    [ "$rc" = 0 ] || : > "$t"
  fi
  if [ -n "$t" ] && [ -s "$t" ]; then line=$(crg_classify "$t" "$head" "$(date -u +%s)" "$id")
  else line=$'unknown\t1\tthe jobs read did not answer'"${GH_REST_STATUS:+ (HTTP $GH_REST_STATUS${GH_REST_REASON:+ $GH_REST_REASON})}"; fi
  [ -n "$t" ] && rm -f "$t"
  CRG_CLASS=${line%%$'\t'*}; line=${line#*$'\t'}; CRG_ATTEMPT=${line%%$'\t'*}; CRG_WHY=${line#*$'\t'}
  # A run that failed AGAIN as infra or unknown after its one re-run is stranded:
  # no lane re-runs it, so the caller makes it visible (CRG_STRANDED=1).
  CRG_STRANDED=0
  [ "$CRG_CLASS" = once ] && case "$CRG_WHY" in *"failed again as infra"*|*"failed again as unknown"*) CRG_STRANDED=1 ;; esac
  if [ "$(_crg_mode "$slug")" = off ] && [ "$CRG_CLASS" != once ] && [ "$CRG_CLASS" != other-head ]; then
    CRG_WHY="the gate is off for $slug (settings row ci_rerun_gate.mode); was $CRG_CLASS: $CRG_WHY"; CRG_CLASS=gate-off
  fi
  if [ "$CRG_CLASS" = deterministic ]; then
    case "$hint" in
      known-flake|known-flake:*) CRG_CLASS=known-flake; CRG_WHY="the caller's flake ledger names every failing test (${hint#known-flake:}); $CRG_WHY" ;;
      main-red:?*) CRG_CLASS=main-red; CRG_WHY="main failed the same job (${hint#main-red:}) at that time; $CRG_WHY" ;;
    esac
  fi
  case "$CRG_CLASS" in
    wait) _crg_note waiting "$slug" "$id" "$head" "$who"; return 2 ;;
    infra|unknown|known-flake|main-red|gate-off) ;;
    *) _crg_note refused "$slug" "$id" "$head" "$who"; return 1 ;;
  esac
  _crg_claim "$slug" "$id" "$head"; rc=$?
  case "$rc" in
    0) _crg_note allowed "$slug" "$id" "$head" "$who"; return 0 ;;
    1) CRG_WHY="this run was already re-run once on this head ($CRG_CLASS: $CRG_WHY)" ;;
    *) CRG_WHY="no once-ledger could be written, so no re-run ($CRG_CLASS: $CRG_WHY)" ;;
  esac
  CRG_CLASS=once
  _crg_note refused "$slug" "$id" "$head" "$who"; return 1
}
