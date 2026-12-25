# shellcheck shell=bash
# bin/lib/video-points-prompt.sh — the video notes of the build stages (BH-10112).
# Sourced only. docs/VIDEO-CONTEXT.md has the format of video-context.json.
#
#   vpp_render <plan|execute|review|qa|pr> <video-context.json> [plan.md] [built.tsv]
#
# Prints the note for one stage, or NOTHING when the file is absent, does not
# read, or has no video: a ticket with no video gets today's prompt, byte for
# byte. The point text comes from the client's video, so the point list rides
# inside an untrusted-input block (bin/lib/untrusted-input.sh) when that lib is
# loadable.
#   plan     every point, the transcript and stills paths, `list not confirmed`
#            when no person confirmed the list, and the `## Video points` rule
#            that bin/lib/plan-validate.py --video-points enforces; then the
#            `## Video context` block (vb_render, bin/lib/video-block.sh, BH-8844).
#   execute  the points the plan maps to a task, each with its still and the
#            transcript lines within video.context_window_s of its time mark,
#            and the built.tsv the builder writes for the PR table.
#   review   every point with its plan mapping and the done|partial|missing rule.
#   qa       the `look` points with their stills; no screenshot = not checked.
#   pr       the PR body section: | id | time | point | plan mapping | built / not built |
#            built only from a built.tsv row, never a default.
# plan, review and qa end with the `## Video frames` block: the images to open,
# each with its time (vf_render, bin/lib/video-frames.sh, BH-8845).

# _vpp_frames <video-context.json> — the frames block, in a subshell so the
# video libs it loads change nothing in the calling stage.
_vpp_frames() {
  ( declare -F vf_render >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/video-frames.sh" 2>/dev/null || exit 0
    vf_render "$1" "${PROJECT:-}" )
}

vpp_render() {
  local stage="${1:-}" ctx="${2:-}" plan="${3:-}" tsv="${4:-}" win body lib
  case "$stage" in plan|execute|review|qa|pr) ;; *) return 2 ;; esac
  [ -n "$ctx" ] && [ -s "$ctx" ] || return 0
  win=15   # settings row video.context_window_s (vc_knob, below, when loadable)
  lib="${BASH_SOURCE[0]%/*}"
  if [ "$stage" = execute ]; then
    declare -F vc_knob >/dev/null 2>&1 || . "$lib/video-context.sh" 2>/dev/null
    declare -F vc_knob >/dev/null 2>&1 && win=$(vc_knob context_window_s "${PROJECT:-}")
  fi
  body=$(python3 -I - "$stage" "$ctx" "$plan" "$tsv" "$win" <<'PY'
import json, os, re, sys
stage, ctxf, planf, tsvf, win = sys.argv[1:6]
try:
    ctx = json.load(open(ctxf, encoding="utf-8"))
    vids = [v for v in ctx.get("videos") or [] if isinstance(v, dict)]
except Exception:
    sys.exit(0)
if not vids:
    sys.exit(0)
win = float(win or 15)

def fmt_t(s):
    s = int(float(s or 0))
    return "%d:%02d" % (s // 60, s % 60)

def still_for(v, at):
    fr = [f for f in v.get("frames") or [] if isinstance(f, dict)]
    best = None
    for f in sorted(fr, key=lambda f: float(f.get("atSec") or 0)):
        if float(f.get("atSec") or 0) <= float(at or 0) or best is None:
            best = f
    if not best:
        return "no still"
    return best.get("file") or best.get("url") or "no still"

def plan_map():
    out = {}
    if not planf or not os.path.isfile(planf):
        return out
    inside, fence = 0, False
    for ln in open(planf, encoding="utf-8", errors="replace").read().splitlines():
        if re.match(r"^\s*(```|~~~)", ln):
            fence = not fence
            continue
        if fence:
            continue
        h = re.match(r"^(#+)\s", ln)
        if h:
            if inside and len(h.group(1)) <= inside:
                inside = 0
            if re.match(r"^#{2,4}\s+video points\b", ln, re.I):
                inside = len(h.group(1))
            continue
        if inside and ln.strip().startswith("|"):
            cells = [c.strip() for c in ln.strip().strip("|").split("|")]
            if cells and not re.match(r"^:?-{2,}:?$", cells[0]):
                out[cells[0].strip("`* ")] = cells[1] if len(cells) > 1 else ""
    return out

def is_task(cell):
    return bool(cell) and not re.match(r"^\s*(not in this ticket|overridden by the written spec)", cell, re.I)

pts = [(v, p) for v in vids for p in (v.get("points") or []) if isinstance(p, dict) and p.get("id")]
pm = plan_map()
L, P, Q = [], [], []
head = "CLIENT VIDEO (BH-10112): this ticket has %d video(s), source %s, videoCheck %s." % (
    len(vids), ctx.get("source") or "?", ctx.get("videoCheck") or "?")
if not ctx.get("listConfirmed"):
    head += " The point list is NOT confirmed by a person: list not confirmed."
problems = [v for v in vids if v.get("status") == "problem"]
for v in problems:
    head += " Video %s has a problem: %s." % (v.get("id"), v.get("statusReason") or "unknown")
for v in [v for v in vids if v.get("status") == "unavailable"]:
    r = str(v.get("statusReason") or "")
    r = r[len("unavailable:"):].strip() if r.lower().startswith("unavailable:") else r
    head += " Video %s is unavailable: %s." % (v.get("id"), r or "no reason given")
if stage == "plan":
    L.append(head + " The whole context (transcript lines with time marks, stills, points) is in %s." % ctxf)
    for v in vids:
        fr = [f.get("file") or f.get("url") for f in v.get("frames") or [] if isinstance(f, dict)]
        L.append("Video %s: %d transcript lines, %d stills%s." % (
            v.get("id"), len(v.get("lines") or []), len(fr), (" (" + ", ".join(str(x) for x in fr if x) + ")") if fr else ""))
    L.append("POINTS (the client's words, in the block below):")
    for v, p in pts:
        P.append("%s [%s, %s] %s" % (p["id"], fmt_t(p.get("atSec")), p.get("kind") or "other", p.get("text") or ""))
    Q.append("VIDEO POINTS RULE: plan.md MUST carry a '## Video points' section with one table row per point id above: "
             "'| <id> | <task id, e.g. T3> |', or '| <id> | not in this ticket: <where it goes> |', or "
             "'| <id> | overridden by the written spec: <quote> |'. A point with no row, or a row that names no task of the plan, "
             "fails the plan gate (bin/lib/plan-validate.py --video-points) before any model review.")
elif stage == "execute":
    tasked = [(v, p) for v, p in pts if is_task(pm.get(p["id"], ""))]
    L.append(head + " The plan maps %d of %d points to its tasks. The whole set is in %s." % (len(tasked), len(pts), ctxf))
    for v, p in tasked:
        at = float(p.get("atSec") or 0)
        near = [l for l in v.get("lines") or [] if isinstance(l, dict) and abs(float(l.get("atSec") or 0) - at) <= win]
        P.append("%s [%s, %s, plan %s] %s" % (p["id"], fmt_t(at), p.get("kind") or "other", pm.get(p["id"]), p.get("text") or ""))
        P.append("  still: %s" % still_for(v, at))
        for l in near:
            P.append("  transcript %s: %s" % (fmt_t(l.get("atSec")), l.get("text") or ""))
    Q.append("VIDEO POINTS BUILT: before your last commit write %s with one line per point above: "
             "'<id><TAB>built<TAB><file:line>' or '<id><TAB>not built<TAB><reason>'. The PR body table reads only this file; "
             "a point with no line shows 'not built'." % os.path.join(os.path.dirname(ctxf), "video-points-built.tsv"))
elif stage == "review":
    L.append(head + " The whole context is in %s." % ctxf)
    for v, p in pts:
        P.append("%s [%s, %s, plan: %s] %s" % (p["id"], fmt_t(p.get("atSec")), p.get("kind") or "other",
                                              pm.get(p["id"]) or "no row", p.get("text") or ""))
    Q.append("VIDEO POINTS REVIEW: for each point above write one line 'VP <id>: done|partial|missing <file:line>'. "
             "A point the plan mapped to a task of this PR that the diff does not deliver (missing) is [BLOCK wrong-data]. "
             "A point the plan put outside this ticket is not judged here.")
elif stage == "qa":
    look = [(v, p) for v, p in pts if p.get("kind") == "look"]
    if not look:
        sys.exit(0)
    L.append(head)
    for v, p in look:
        P.append("%s [%s] %s :: client still: %s" % (p["id"], fmt_t(p.get("atSec")), p.get("text") or "", still_for(v, p.get("atSec"))))
    Q.append("VIDEO LOOK POINTS: for each look point above, take a screenshot of the built screen at that point, put it side by side "
             "with the client still, and write the differences in plain words. A look point with no screenshot is 'not checked', never 'pass'.")
elif stage == "pr":
    built = {}
    if tsvf and os.path.isfile(tsvf):
        for ln in open(tsvf, encoding="utf-8", errors="replace"):
            c = ln.rstrip("\n").split("\t")
            if len(c) >= 2 and c[1].strip() in ("built", "not built"):
                built[c[0].strip()] = (c[1].strip(), c[2].strip() if len(c) > 2 else "")
    def cell(s):
        return str(s or "").replace("|", "\\|").replace("\n", " ")
    L.append("## Video points")
    L.append("")
    if not ctx.get("listConfirmed"):
        L.append("List not confirmed by a person.")
        L.append("")
    L.append("| id | time | point | plan mapping | built / not built |")
    L.append("|---|---|---|---|---|")
    for v, p in pts:
        b, where = built.get(p["id"], ("not built", "no row in video-points-built.tsv"))
        L.append("| %s | %s | %s | %s | %s |" % (p["id"], fmt_t(p.get("atSec")), cell(p.get("text")),
                                               cell(pm.get(p["id"]) or "no row"), cell(b + (": " + where if where else ""))))
print("\n".join(L + P + Q) if stage == "pr" else "\n".join(L) + "\n\x1e\n" + "\n".join(P) + "\n\x1e\n" + "\n".join(Q))
PY
) || return 0
  if [ -z "$body" ]; then
    # QA has no note for a video with no look point, and still gets its images.
    [ "$stage" = qa ] && _vpp_frames "$ctx"
    return 0
  fi
  if [ "$stage" = pr ]; then printf '%s\n' "$body"; return 0; fi
  # Only the point list (the client's words) is wrapped: the rule lines
  # around it are instructions and must stay outside the untrusted block.
  local pre pts post rs=$'\x1e'
  pre="${body%%"$rs"*}"; post="${body#*"$rs"}"; pts="${post%%"$rs"*}"; post="${post#*"$rs"}"
  pre="${pre%$'\n'}"; pts="${pts#$'\n'}"; pts="${pts%$'\n'}"; post="${post#$'\n'}"
  printf '%s\n' "$pre"
  declare -F ui_wrap >/dev/null 2>&1 || . "$lib/untrusted-input.sh" 2>/dev/null
  if [ -n "$pts" ] && declare -F ui_wrap >/dev/null 2>&1; then
    printf '%s\n' "$pts" | ui_wrap ticket-thread
  elif [ -n "$pts" ]; then
    printf '%s\n' "$pts"
  fi
  printf '%s\n\n' "$post"
  # PLAN also gets the `## Video context` block: title, duration and the timed
  # transcript (BH-8844, bin/lib/video-block.sh).
  if [ "$stage" = plan ]; then
    declare -F vb_render >/dev/null 2>&1 || . "$lib/video-block.sh" 2>/dev/null
    declare -F vb_render >/dev/null 2>&1 && vb_render "$ctx" plan "${PROJECT:-}"
  fi
  case "$stage" in plan|review|qa) _vpp_frames "$ctx" ;; esac
  return 0
}

# vpp_repair_note <plan-gate.txt> — one sentence for the plan repair pass when
# the gate refused video points; nothing otherwise.
vpp_repair_note() {
  local ids
  ids=$(sed -n 's/^  UNTRACED: video point — \([^:]*\):.*/\1/p' "${1:-/dev/null}" 2>/dev/null | tr '\n' ' ')
  [ -n "$ids" ] || return 0
  printf ' Also add a row to the plan'"'"'s '"'"'## Video points'"'"' table for each of these client video points: %s. Map each to a task id the plan defines, or write '"'"'not in this ticket: <where>'"'"' or '"'"'overridden by the written spec: <quote>'"'"'.' "${ids% }"
}
