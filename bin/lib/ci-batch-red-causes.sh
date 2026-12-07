#!/bin/bash
# bin/lib/ci-batch-red-causes.sh — one cause per red merge-queue batch (BH-9410).
# Sourced by bin/ci-batch-red-report.sh (the `--causes` table and the
# `causes=` field of the tick line), never executed.
#
# cbr_classify <runs_dir> <cut_epoch> prints one TSV row per readable red batch
# record (`concl red`, not `unread`) created at or after cut_epoch, oldest first:
#   run_id  created  culprit  cause  suites
# culprit is `<pr>@<head12>` (comma list) or `-`; suites is the failing suites,
# `job:<name>` rows included, comma list, or `-`.
#
# It reads local files only: no gh call, no network, no model call. A missing
# dir or file is "no evidence", never an error.
#   $runs_dir/<run_id>                       batch records (the report's step 4)
#   $HARNESS/state/merge-conductor/eject-cause/<owner>_<repo>_<pr>
#                                            the conductor's ec_record lines
#   $HARNESS/builds/pool-<proj>-*/gate.txt, $HARNESS/builds/<proj>-*/gate.txt
#     and <build>/selection-gate/selection.txt  the builder selection gate
#   $HARNESS/state/selection-gate/baseline/<sha>/<suite, / as _>, .primed
#   $HARNESS/state/selection-gate/prime.tsv  main red evidence
#   $CBR_RANDOM_DIR/*.tsv                    known random-dependent tests
#     (catalog/ci-batch-red-random.d/; the caller sets the dir; empty or
#     missing = no rows). Rows: match TAB test_file TAB settings_row TAB
#     since_iso TAB until_iso|- TAB ref. `#` lines and lines with fewer than 5
#     fields are skipped. A row whose since or until is not a date is dropped
#     with one stderr line.
#   $CBR_WRAPPER_DIR/*.tsv                   wrapper suites (BH-11517)
#     (catalog/ci-batch-red-wrappers.d/; the caller sets the dir; empty or
#     missing = no rows). Rows: wrapper TAB root TAB ref, each path
#     tests/<name>.sh. `#` and empty lines are skipped; a bad path or
#     wrapper = root drops the row with one stderr line.
# Every gate.txt is read once per call, not once per batch.
#
# ROOTS (BH-11517). In a batch, a failing suite W is "wrapped" when a wrapper
# row (W, R) exists and R also fails in that batch: W failed only because it
# runs R. One hop: a row must name the final root. Every other failing entry is
# a root. THE RULE below reads the roots only; the `suites` column still lists
# every failing suite. cbr_roots and cbr_prequeue are further down.
#
# Callers set: HARNESS (or H; empty = rc 1, no default root), CBR_REPO (owner/repo), CBR_EJECT_WINDOW_S and
# CBR_MAINRED_WINDOW_S (the report reads them from the lane knobs
# CI_BATCH_RED_EJECT_WINDOW_S and CI_BATCH_RED_MAINRED_WINDOW_S; 7200 here is
# only the fallback when a caller sets nothing).
#
# THE RULE. The first cause that holds is the batch's cause:
#   1 main-red             a root suite was red on main in
#                          [created - MAINRED window, created]: a baseline file
#                          `red` whose sha dir (or its .primed) has an mtime in
#                          the window, a prime.tsv `red` row of such a sha, or a
#                          gate.txt (mtime in the window) whose baseline-red:
#                          lists the suite.
#   2 seeded-random        (BH-9410, comment 6780574176) the batch has a
#                          failing entry, and EVERY failing entry (suite or
#                          job:<name>) equals the match of a catalog row with
#                          since <= created < until (until `-` = open). An
#                          exact string match: never a prefix or a substring.
#                          Before flake, because a known sampler fault also
#                          passes on a re-run; it needs every entry, so a real
#                          broken suite next to it never hides behind it.
#   3 flake                the batch's tree is the tree of a green record.
#   4 unchanged-requeue    a culprit's eject line is `again`, or the same
#                          (pr, head) has an eject line before the batch.
#   5 first-run            a culprit head has no gate.txt, or its newest gate.txt
#                          rc is could-not-run, no-selection or off, or its
#                          selection.txt omits a failing suite. With no culprit:
#                          a readable legacy `gate` line omits a failing suite.
#   6 gate-green-batch-red a culprit head's newest gate.txt is rc 0, or rc 1
#                          whose red: omits a failing suite, and that suite is
#                          in its selection.txt when one exists. With no
#                          culprit: a legacy `gate` line lists a failing suite.
#   7 unknown              none of the above.
# A culprit is a member PR with an eject line of cause batch-red or checks at
# an epoch in [created, created + EJECT window]. Rules 3-5 need at least one
# failing suite (not a `job:<name>` row): a batch that failed only on a job has
# only the batch-level causes (main-red cannot hold, so seeded-random or flake)
# or unknown.
#
# rc 0 with rows (or none: no runs dir, no red record); rc 1 when there is no
# harness root or no temp dir, which a caller reads as "unreadable".
#
# CBR_CAUSES is the fixed cause order every reader prints.
CBR_CAUSES="main-red seeded-random first-run gate-green-batch-red flake unchanged-requeue unknown"

# _cbr_suite_ok <path> — a wrapper catalog path: tests/<name>.sh, no `..`.
_cbr_suite_ok() {
  case "$1" in tests/*.sh) ;; *) return 1 ;; esac
  case "$1" in *..*|*[[:space:]]*) return 1 ;; esac
  return 0
}

# _cbr_wrappers [quiet] — the wrapper rows of $CBR_WRAPPER_DIR/*.tsv
#   (catalog/ci-batch-red-wrappers.d/; empty or missing = no rows), one
#   `W<TAB>wrapper<TAB>root` line each. `#` and empty lines are skipped. A row
#   with a bad path or wrapper = root is dropped with one stderr line, none
#   with `quiet`. rc 0.
_cbr_wrappers() {
  local q="${1:-}" wd="${CBR_WRAPPER_DIR:-}" f w r ln
  [ -n "$wd" ] && [ -d "$wd" ] || return 0
  for f in "$wd"/*.tsv; do
    [ -r "$f" ] || continue
    ln=0
    while IFS=$'\t' read -r w r _ || [ -n "$w" ]; do
      ln=$((ln + 1))
      case "$w" in ''|'#'*) continue ;; esac
      if ! _cbr_suite_ok "$w" || ! _cbr_suite_ok "$r" || [ "$w" = "$r" ]; then
        [ -n "$q" ] || echo "ci-batch-red-causes: $f:$ln: bad wrapper row '$w' -> '$r' — row dropped" >&2
        continue
      fi
      printf 'W\t%s\t%s\n' "$w" "$r"
    done < "$f"
  done
  return 0
}

# _cbr_fastlint <harness> — the conductor's PREQUEUE_FAST_LINT result lines
#   (bin/lib/mc-prequeue.d/fast-lints.sh _pq_fl_line) of
#   $h/logs/merge-conductor.log.1 then .log, one line each:
#   L<TAB>epoch<TAB>key<TAB>word<TAB>head<TAB>red<TAB>unfinished<TAB>preexisting<TAB>could-not-run<TAB>reason
#   key is `<owner/repo>#<pr>` in lower case. The stamp `YYYY-MM-DD HH:MM:SSZ`
#   becomes an epoch in awk (civil-date arithmetic); a line with a bad stamp is
#   skipped. A PREQUEUE_FAST_LINT_REAP line never matches. rc 0.
_cbr_fastlint() {
  local h="$1" f
  for f in "$h/logs/merge-conductor.log.1" "$h/logs/merge-conductor.log"; do
    [ -r "$f" ] && grep -F ' PREQUEUE_FAST_LINT ' "$f" 2>/dev/null
  done | awk '
    function dfc(y, m, d,   era, yoe, doy, doe) {
      y -= (m <= 2); era = int((y >= 0 ? y : y - 399) / 400); yoe = y - era * 400
      doy = int((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5) + d - 1
      doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
      return era * 146097 + doe - 719468
    }
    $4 != "PREQUEUE_FAST_LINT" { next }
    $1 !~ /^[0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]$/ || $2 !~ /^[0-2][0-9]:[0-5][0-9]:[0-6][0-9]Z$/ { next }
    {
      split($1, D, "-"); split(substr($2, 1, 8), T, ":")
      if (D[2] + 0 < 1 || D[2] + 0 > 12 || D[3] + 0 < 1 || D[3] + 0 > 31) next
      ep = dfc(D[1] + 0, D[2] + 0, D[3] + 0) * 86400 + T[1] * 3600 + T[2] * 60 + T[3]
      hd = "-"; rd = "none"; un = "none"; pe = "none"; cn = "none"; rs = ""
      for (i = 6; i <= NF; i++) {
        if ($i ~ /^reason=/) break
        if ($i ~ /^head=/) hd = substr($i, 6)
        else if ($i ~ /^red=/) rd = substr($i, 5)
        else if ($i ~ /^unfinished=/) un = substr($i, 12)
        else if ($i ~ /^preexisting=/) pe = substr($i, 13)
        else if ($i ~ /^could-not-run=/) cn = substr($i, 15)
      }
      p = index($0, " reason="); if (p > 0) rs = substr($0, p + 8)
      gsub(/\t/, " ", rs)
      printf "L\t%d\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", ep, tolower($3), $5, (hd == "" ? "-" : hd), rd, un, pe, cn, rs
    }'
  return 0
}

# _cbr_gather <tmp> <runs> <cut> <mode> <harness> — every input of the rule
#   into <tmp>/in, one tagged TSV line each. rc 0 with at least one red record,
#   rc 2 with none. Mode `classify` reads steps 1-5 and the wrapper rows;
#   mode `roots` reads the records and the wrapper rows only; mode `prequeue`
#   reads the records, the wrapper rows, the fast-lint catalog (C rows) and
#   the PREQUEUE_FAST_LINT lines (L rows). So a bad catalog row is named on
#   stderr once per --causes call (by classify).
_cbr_gather() {
  local t="$1" runs="$2" cut="$3" mode="$4" h="$5" proj slug f pr g d
  local repo="${CBR_REPO:-}"
  proj="${repo##*/}"; slug="${repo//\//_}"
  # 1. records: R rows (red, readable, in the window) and G rows (green trees)
  local -a recs=()
  for f in "$runs"/[0-9]*; do
    case "$f" in *.strikes|*.tmp) continue ;; esac
    [ -f "$f" ] && recs+=("$f")
  done
  if [ "${#recs[@]}" -gt 0 ]; then
    awk -v cut="$cut" '
      FNR == 1 {
        use = 0; split($0, h, " ")
        if (h[1] != "run" || h[5] != "created" || h[7] != "concl" || h[9] != "tree" || h[11] != "prs") next
        if (h[8] == "green") { if (h[10] != "-") print "G\t" h[10]; next }
        if (h[8] != "red" || h[13] == "unread" || h[6] + 0 < cut) next
        use = 1; r = h[2]; C[r] = h[6] + 0; TR[r] = h[10]; P[r] = h[12]; S[r] = ""; L[r] = ""; ord[++n] = r; next
      }
      !use { next }
      { split($0, x, "\t") }
      x[1] == "fail" && index("," S[r] ",", "," x[2] ",") == 0 { S[r] = S[r] (S[r] == "" ? "" : ",") x[2]; next }
      x[1] == "gate" { L[r] = L[r] (L[r] == "" ? "" : ";") x[2] "=" x[3] "=" x[4]; next }
      END { for (i = 1; i <= n; i++) { r = ord[i]
              printf "R\t%s\t%d\t%s\t%s\t%s\t%s\n", r, C[r], TR[r], P[r], (S[r] == "" ? "-" : S[r]), (L[r] == "" ? "-" : L[r]) } }
    ' "${recs[@]}" > "$t/in" 2>/dev/null
  else
    : > "$t/in"
  fi
  grep -q '^R' "$t/in" || return 2
  if [ "$mode" = classify ]; then
    # 2. eject lines of every member PR of those batches
    for pr in $(awk -F'\t' '$1 == "R" && $5 != "-" { n = split($5, p, ","); for (i = 1; i <= n; i++) print p[i] }' "$t/in" | LC_ALL=C sort -un); do
      f="$h/state/merge-conductor/eject-cause/${slug}_$pr"
      [ -r "$f" ] && awk -F'\t' -v p="$pr" 'NF >= 4 && $1 ~ /^[0-9]+$/ { print "E\t" p "\t" $1 "\t" $2 "\t" $3 "\t" $4 }' "$f" >> "$t/in" 2>/dev/null
    done
    # 3. gate.txt files (one read each) and their selection lists
    local -a gates=()
    for g in "$h/builds/pool-$proj-"*/gate.txt "$h/builds/$proj-"*/gate.txt; do [ -f "$g" ] && gates+=("$g"); done
    if [ "${#gates[@]}" -gt 0 ]; then
      stat -c '%Y %n' "${gates[@]}" 2>/dev/null | awk '{ m = $1; sub(/^[0-9]+ /, ""); print "M\t" $0 "\t" m }' > "$t/gm"
      awk '
        FNR == 1 && FILENAME != mf { if (NR != FNR) flush(); fn = FILENAME; hd = ""; rc = ""; red = "-"; br = "-" }
        FILENAME == mf { split($0, x, "\t"); MT[x[2]] = x[3]; next }
        /^head: / { hd = substr($0, 7) } /^rc: / { rc = substr($0, 5) }
        /^red: / { red = substr($0, 6) } /^baseline-red: / { br = substr($0, 15) }
        function flush(  sp, d) {
          if (fn == "" || hd == "") return
          d = fn; sub(/\/gate\.txt$/, "", d); sp = d "/selection-gate/selection.txt"
          printf "T\t%s\t%d\t%s\t%s\t%s\t%s\n", hd, MT[fn] + 0, rc, (red == "" ? "-" : red), (br == "" ? "-" : br), sp
          fn = ""
        }
        END { flush() }
      ' mf="$t/gm" "$t/gm" "${gates[@]}" >> "$t/in" 2>/dev/null
      for g in "${gates[@]}"; do
        d="${g%/gate.txt}/selection-gate/selection.txt"
        [ -r "$d" ] && awk -v sp="$d" 'NF { print "S\t" sp "\t" $1 }' "$d" >> "$t/in" 2>/dev/null
        [ -r "$d" ] && printf 'X\t%s\n' "$d" >> "$t/in"
      done
    fi
    # 4. main red evidence: baseline sha dirs and their red files, prime.tsv
    local bd="$h/state/selection-gate/baseline"
    if [ -d "$bd" ]; then
      for d in "$bd"/*/; do
        d="${d%/}"; [ -d "$d" ] || continue
        printf 'B\t%s\t%s\n' "${d##*/}" "$(stat -c %Y "$d" 2>/dev/null || echo 0)" >> "$t/in"
        [ -e "$d/.primed" ] && printf 'B\t%s\t%s\n' "${d##*/}" "$(stat -c %Y "$d/.primed" 2>/dev/null || echo 0)" >> "$t/in"
        for f in "$d"/*; do
          [ -f "$f" ] || continue
          [ "$(head -c 4 "$f" 2>/dev/null)" = red ] && printf 'F\t%s\t%s\n' "${d##*/}" "${f##*/}" >> "$t/in"
        done
      done
    fi
    [ -r "$h/state/selection-gate/prime.tsv" ] \
      && awk -F'\t' 'NF == 3 && $3 == "red" { print "P\t" $1 "\t" $2 }' "$h/state/selection-gate/prime.tsv" >> "$t/in" 2>/dev/null
    # 5. the known random-dependent tests: Q rows, dates as epochs, once per call
    local rd="${CBR_RANDOM_DIR:-}" m tf sr si ui ln se ue
    if [ -n "$rd" ] && [ -d "$rd" ]; then
      for f in "$rd"/*.tsv; do
        [ -r "$f" ] || continue
        ln=0
        while IFS=$'\t' read -r m tf sr si ui _ || [ -n "$m" ]; do
          ln=$((ln + 1))
          case "$m" in ''|'#'*) continue ;; esac
          [ -n "$ui" ] || continue
          # An empty date is bad too: GNU date -d "" answers today's 00:00Z.
          se=""; [ -n "$si" ] && se=$(date -u -d "$si" +%s 2>/dev/null)
          [ -n "$se" ] || { echo "ci-batch-red-causes: $f:$ln: bad date '$si' — row dropped" >&2; continue; }
          ue=0
          if [ "$ui" != - ]; then
            ue=""; [ -n "$ui" ] && ue=$(date -u -d "$ui" +%s 2>/dev/null)
            [ -n "$ue" ] || { echo "ci-batch-red-causes: $f:$ln: bad date '$ui' — row dropped" >&2; continue; }
          fi
          printf 'Q\t%s\t%s\t%s\n' "$m" "$se" "$ue" >> "$t/in"
        done < "$f"
      done
    fi
  fi
  # 6. the wrapper rows (BH-11517): W rows, every mode. Only classify names a
  #    bad row on stderr, so one --causes call prints it once.
  if [ "$mode" = classify ]; then _cbr_wrappers >> "$t/in"; else _cbr_wrappers quiet >> "$t/in"; fi
  # 7. mode prequeue: the fast-lint catalog (C rows: id, suite) and the
  #    conductor's PREQUEUE_FAST_LINT lines (L rows)
  if [ "$mode" = prequeue ]; then
    [ -n "${CBR_FASTLINT_CATALOG:-}" ] && [ -r "$CBR_FASTLINT_CATALOG" ] \
      && awk -F'\t' '$1 !~ /^#/ && NF >= 3 && $1 != "" && $3 != "" { print "C\t" $1 "\t" $3 }' "$CBR_FASTLINT_CATALOG" >> "$t/in" 2>/dev/null
    _cbr_fastlint "$h" >> "$t/in"
  fi
  return 0
}

# _cbr_rule <tmp> <mode> — THE RULE over <tmp>/in, unsorted rows on stdout:
#   classify  run_id  created  culprit  cause  suites
#   roots     root  batches  wrapped
#   prequeue  created  run_id  pr  row  fast_lint  head  gate
_cbr_rule() {
  local t="$1" mode="$2" ew mw
  ew="${CBR_EJECT_WINDOW_S:-7200}"; mw="${CBR_MAINRED_WINDOW_S:-7200}"
  case "$ew" in ''|*[!0-9]*) ew=7200 ;; esac
  case "$mw" in ''|*[!0-9]*) mw=7200 ;; esac
  awk -F'\t' -v ew="$ew" -v mw="$mw" -v mode="$mode" -v repo="${CBR_REPO:-}" '
    function same(a, b) { return length(a) >= 7 && length(b) >= 7 && (index(a, b) == 1 || index(b, a) == 1) }
    function has(csv, v) { return index("," csv ",", "," v ",") > 0 }
    function us(s,   u) { u = s; gsub("/", "_", u); return u }
    $1 == "R" { nr++; RID[nr] = $2; RC_[nr] = $3; RTAB[nr] = $4; RP[nr] = $5; RSU[nr] = $6; RL[nr] = $7; next }
    $1 == "G" { GT[$2] = 1; next }
    $1 == "E" { ne++; EP[ne] = $2; EE[ne] = $3 + 0; EH[ne] = $4; EO[ne] = $5; EC[ne] = $6; next }
    $1 == "T" { nt++; TH[nt] = $2; TM[nt] = $3 + 0; TRC[nt] = $4; TRED[nt] = $5; TBR[nt] = $6; TSP[nt] = $7; next }
    $1 == "S" { SEL[$2, $3] = 1; next }
    $1 == "X" { SX[$2] = 1; next }
    $1 == "B" { nb++; BS[nb] = $2; BM[nb] = $3 + 0; next }
    $1 == "F" { BF[$2, $3] = 1; next }
    $1 == "P" { PR_[$2, $3] = 1; next }
    $1 == "Q" { nq++; QM[nq] = $2; QS[nq] = $3 + 0; QU[nq] = $4 + 0; next }
    $1 == "W" { WR[$2] = $3; next }
    $1 == "C" { ncc++; CID[ncc] = $2; CSU[ncc] = $3; next }
    $1 == "L" { nl_++; LE[nl_] = $2 + 0; LK[nl_] = $3; LW[nl_] = $4; LH[nl_] = $5; LRD[nl_] = $6; LUN[nl_] = $7; LPE[nl_] = $8; LCN[nl_] = $9; LRS[nl_] = $10; next }
    # a catalog row names entry e at batch time c (exact match, [since, until))
    function known(e, c,   i) { for (i = 1; i <= nq; i++) if (QM[i] == e && QS[i] <= c && (QU[i] == 0 || c < QU[i])) return 1; return 0 }
    function mainred(s, c,   i, lo) {
      lo = c - mw
      for (i = 1; i <= nb; i++) if (BM[i] >= lo && BM[i] <= c && (((BS[i], us(s)) in BF) || ((BS[i], s) in PR_))) return 1
      for (i = 1; i <= nt; i++) if (TM[i] >= lo && TM[i] <= c && has(TBR[i], s)) return 1
      return 0
    }
    # newest gate.txt index for head h, 0 when none
    function gate(hd,   i, b) { b = 0; for (i = 1; i <= nt; i++) if (same(TH[i], hd) && (b == 0 || TM[i] > TM[b])) b = i; return b }
    # sorted unique comma list of the keys of array a
    function csvsort(a,   k, n, i, j, v, o, s) {
      n = 0; for (k in a) o[++n] = k
      for (i = 2; i <= n; i++) { v = o[i]; for (j = i - 1; j >= 1 && o[j] > v; j--) o[j + 1] = o[j]; o[j + 1] = v }
      s = ""; for (i = 1; i <= n; i++) s = s (i > 1 ? "," : "") o[i]
      return s
    }
    # the fast-lint result of catalog row id for PR key key at batch time c
    function fl(key, id, c,   i, b, w, rs) {
      b = 0; for (i = 1; i <= nl_; i++) if (LK[i] == key && LE[i] <= c && (b == 0 || LE[i] >= LE[b])) b = i
      FLH = "-"
      if (b == 0) return "not run"
      FLH = (LH[b] == "" ? "-" : LH[b])
      if (has(LRD[b], id)) return "red"
      if (has(LUN[b], id)) return "unfinished"
      if (has(LPE[b], id)) return "preexisting"
      if (has(LCN[b], id)) return "could-not-run"
      if (LW[b] == "green" || LW[b] == "red") return "green"
      rs = LRS[b]; sub(/ .*/, "", rs)
      return "not run (" (rs == "" ? LW[b] : rs) ")"
    }
    # the gate column for PR pr and root s of batch k
    function gcol(k, pr, s,   n, i, gx, ll, w, ran) {
      n = split(RL[k] == "-" ? "" : RL[k], ll, ";")
      for (i = 1; i <= n; i++) {
        split(ll[i], gx, "=")
        if (gx[1] != pr) continue
        if (gx[2] == "?") return "?"
        ran = has(gx[3], s)
        if (!ran) for (w in WR) if (WR[w] == s && has(gx[3], w)) { ran = 1; break }
        return gx[2] ":" (ran ? "ran" : "not-ran")
      }
      return "-"
    }
    END {
      for (k = 1; k <= nr; k++) {
        c = RC_[k] + 0; na = split(RSU[k] == "-" ? "" : RSU[k], all, ","); nreal = 0
        # roots (BH-11517): a failing entry W is wrapped when a wrapper row
        # (W, R) exists and R fails in the same batch (one hop); every other
        # failing entry is a root. The rule reads the roots only. Should rows
        # wrap every entry (a cycle), every entry stays a root.
        ns = 0; delete fs; delete WP
        for (i = 1; i <= na; i++) {
          if ((all[i] in WR) && has(RSU[k], WR[all[i]])) WP[all[i]] = WR[all[i]]
          else fs[++ns] = all[i]
        }
        if (ns == 0) { delete WP; for (i = 1; i <= na; i++) fs[++ns] = all[i] }
        if (mode == "roots") {
          delete seen
          for (w in WP) { RW[WP[w], w] = 1; RTS[WP[w]] = 1; if (!(WP[w] in seen)) { seen[WP[w]] = 1; RB[WP[w]]++ } }
          continue
        }
        if (mode == "prequeue") {
          np = split(RP[k] == "-" ? "" : RP[k], pp, ",")
          for (i = 1; i <= ns; i++) for (j = 1; j <= ncc; j++) {
            if (CSU[j] != fs[i]) continue
            for (m = 1; m <= np; m++) {
              v = fl(tolower(repo) "#" pp[m], CID[j], c)
              printf "%d\t%s\t%s\t%s\t%s\t%s\t%s\n", c, RID[k], pp[m], CID[j], v, FLH, gcol(k, pp[m], fs[i])
            }
          }
          continue
        }
        for (i = 1; i <= ns; i++) if (fs[i] !~ /^job:/) real[++nreal] = fs[i]
        # culprits: member PRs ejected for batch-red or checks in [c, c + ew]
        nc = 0; cul = ""; delete CPR; delete CHD; delete CJ
        np = split(RP[k] == "-" ? "" : RP[k], pp, ",")
        for (j = 1; j <= ne; j++) {
          if (EE[j] < c || EE[j] > c + ew || (EC[j] != "batch-red" && EC[j] != "checks")) continue
          mem = 0; for (i = 1; i <= np; i++) if (pp[i] == EP[j]) mem = 1
          if (!mem) continue
          dup = 0; for (i = 1; i <= nc; i++) if (CPR[i] == EP[j] && same(CHD[i], EH[j])) dup = 1
          if (dup) continue
          nc++; CPR[nc] = EP[j]; CHD[nc] = EH[j]; CJ[nc] = j
          cul = cul (cul == "" ? "" : ",") EP[j] "@" substr(EH[j], 1, 12)
        }
        cause = "unknown"
        # 1 main-red
        for (i = 1; i <= nreal; i++) if (mainred(real[i], c)) { cause = "main-red"; break }
        # 2 seeded-random: every failing entry is a known random-dependent test
        if (cause == "unknown" && ns > 0) {
          kn = 1; for (i = 1; i <= ns; i++) if (!known(fs[i], c)) { kn = 0; break }
          if (kn) cause = "seeded-random"
        }
        # 3 flake
        if (cause == "unknown" && RTAB[k] != "-" && (RTAB[k] in GT)) cause = "flake"
        if (cause == "unknown" && nreal > 0) {
          # 4 unchanged-requeue
          for (i = 1; i <= nc && cause == "unknown"; i++) {
            if (EO[CJ[i]] == "again") { cause = "unchanged-requeue"; break }
            for (j = 1; j <= ne; j++) if (EP[j] == CPR[i] && same(EH[j], CHD[i]) && EE[j] < c) { cause = "unchanged-requeue"; break }
          }
        }
        if (cause == "unknown" && nreal > 0) {
          fr = 0; gg = 0
          if (nc > 0) {
            for (i = 1; i <= nc; i++) {
              b = gate(CHD[i])
              if (b == 0 || TRC[b] == "could-not-run" || TRC[b] == "no-selection" || TRC[b] == "off") { fr = 1; continue }
              hs = (TSP[b] in SX)
              for (m = 1; m <= nreal; m++) {
                s = real[m]
                if (hs && !((TSP[b], s) in SEL)) { fr = 1; continue }
                if (TRC[b] == "0" || (TRC[b] == "1" && !has(TRED[b], s))) gg = 1
              }
            }
          } else {
            nl = split(RL[k] == "-" ? "" : RL[k], ll, ";")
            for (i = 1; i <= nl; i++) {
              split(ll[i], gx, "=")
              if (gx[2] == "?") continue
              for (m = 1; m <= nreal; m++) { if (has(gx[3], real[m])) gg = 1; else fr = 1 }
            }
          }
          if (fr) cause = "first-run"; else if (gg) cause = "gate-green-batch-red"
        }
        printf "%s\t%d\t%s\t%s\t%s\n", RID[k], c, (cul == "" ? "-" : cul), cause, RSU[k]
      }
      if (mode == "roots") for (s in RTS) {
        delete one; for (x in RW) { split(x, xx, SUBSEP); if (xx[1] == s) one[xx[2]] = 1 }
        printf "%s\t%d\t%s\n", s, RB[s], csvsort(one)
      }
    }' "$t/in"
}

# _cbr_run <mode> <runs_dir> <cut_epoch> — temp dir, gather, rule, sort,
#   cleanup. rc 1 with no harness root or no temp dir; rc 0 otherwise.
_cbr_run() {
  local mode="$1" runs="$2" cut="$3" h="${HARNESS:-${H:-}}" t tab
  # No harness root: refuse (rc 1), never a default root (D43).
  [ -n "$h" ] || return 1
  case "$cut" in ''|*[!0-9]*) cut=0 ;; esac
  [ -d "$runs" ] || return 0
  t=$(mktemp -d "${TMPDIR:-/tmp}/cbr.XXXXXX") || return 1
  tab=$(printf '\t')
  if _cbr_gather "$t" "$runs" "$cut" "$mode" "$h"; then
    case "$mode" in
      roots)    _cbr_rule "$t" roots | LC_ALL=C sort -t "$tab" -k2,2nr -k1,1 ;;
      prequeue) _cbr_rule "$t" prequeue | LC_ALL=C sort -t "$tab" -k1,1n -k2,2n -k3,3n -k4,4 | cut -f2- ;;
      *)        _cbr_rule "$t" classify | LC_ALL=C sort -t "$tab" -k2,2n -k1,1n ;;
    esac
  fi
  rm -rf "$t"
  return 0
}

cbr_classify() { _cbr_run classify "$@"; }

# cbr_roots <runs_dir> <cut_epoch> (BH-11517) — one row per root that wrapped
#   at least one failing suite in a readable red batch of the window:
#     root  batches  wrapped        (wrapped: sorted unique comma list)
#   batches desc, then root. rc as cbr_classify.
cbr_roots() { _cbr_run roots "$@"; }

# cbr_prequeue <runs_dir> <cut_epoch> (BH-11517) — the pre-queue result: one
#   row per (red batch, member PR, fast-lint catalog row) where a root of the
#   batch is the row's suite (catalog/prequeue-fast-lints.tsv column 3,
#   $CBR_FASTLINT_CATALOG), oldest batch first:
#     pq_run_id  pr  row  fast_lint  head  gate
#   fast_lint reads the newest PREQUEUE_FAST_LINT line of `<owner/repo>#<pr>`
#   (lower case, exact) stamped at or before the batch: the row id in red=,
#   unfinished=, preexisting= or could-not-run= (exact comma-list match) gives
#   that word; word green or red with the id in no list is `green`; word none
#   is `not run (<first word of reason>)`; no line is `not run`. head is the
#   line's head=, else `-`. gate is the batch record's `gate <pr>` line:
#   `<verdict>:ran` when its suites hold the root or a wrapper of it,
#   `<verdict>:not-ran` otherwise, `?` unreadable, `-` no gate line.
#   Only merge-conductor.log and .log.1 are read. rc as cbr_classify.
cbr_prequeue() { _cbr_run prequeue "$@"; }

# cbr_counts — the cbr_classify rows on stdin as the tick line field value:
#   main-red:<n>,seeded-random:<n>,first-run:<n>,gate-green-batch-red:<n>,flake:<n>,unchanged-requeue:<n>,unknown:<n>
cbr_counts() {
  awk -F'\t' -v order="$CBR_CAUSES" '
    NF >= 4 { n[$4]++ }
    END { k = split(order, o, " "); for (i = 1; i <= k; i++) printf "%s%s:%d", (i > 1 ? "," : ""), o[i], n[o[i]] + 0; print "" }'
}

# THE MEMBER RULE (BH-11255). The member PRs of a merge-queue batch run, from
# the run object of actions/runs or a workflow run list. The first rule that
# gives a PR wins; the list is unique and sorted by number:
#   title    display_title starts `merge queue: checking ` or `merge queue:
#            merged `: the `#<n>` tokens before the first of ` on main`,
#            `, stacked on`, `: ` (a `stacked on #n` PR is not a member).
#   message  the first line of head_commit.message is exactly `Merge of PR <n>`
#            (Mergify's shape since 2026-11).
#   hash     every `#<n>` on that first line (the BH-8048 rule).
#   none     `-`.
# cbr_members_def prints the jq def `cbr_members` (run object ->
# [<csv|->, <source>]); cbr_members_jq prints a whole program that prints
# `<csv|-> <source>` for one run object.
cbr_members_def() {
  cat <<'JQ'
def cbr_members:
  ((.display_title // "") | tostring) as $t
  | ((.head_commit.message // "") | tostring | split("\n")[0]) as $m
  | (if (($t | startswith("merge queue: checking ")) or ($t | startswith("merge queue: merged ")))
     then [$t | sub("^merge queue: (checking|merged) "; "") | [splits(" on main|, stacked on|: ")][0] | scan("#([0-9]+)")[0]]
     else [] end) as $ti
  | (if ($ti | length) > 0 then [$ti, "title"]
     elif ($m | test("^Merge of PR [0-9]+$")) then [[$m | capture("(?<n>[0-9]+)$").n], "message"]
     else ([$m | scan("#([0-9]+)")[0]]) as $h
       | if ($h | length) > 0 then [$h, "hash"] else [[], "none"] end
     end)
  | [(.[0] | unique_by(tonumber) | join(",") | if . == "" then "-" else . end), .[1]];
JQ
}
cbr_members_jq() { cbr_members_def; printf '%s\n' 'cbr_members | "\(.[0]) \(.[1])"'; }

# cbr_inputs <ledger_red> — the --causes inputs line (BH-11255): how much of
# each input the rule above read. ledger_red is the caller's count of red
# merge-queue rows in the ci-batches answer, or `-` when it had none. Local
# files only, no write, rc 0.
#   ci-batch-red-causes-inputs: ledger_red=<n|-> eject_files=<n> gate_files=<n> baseline_shas=<n> prime_red=<n> fastlint_lines=<n> wrappers=<n>
# fastlint_lines (BH-11517) counts the PREQUEUE_FAST_LINT lines of
# logs/merge-conductor.log.1 and .log; wrappers counts the good wrapper rows
# (bad rows quietly left out).
cbr_inputs() {
  local lr="${1:--}" h="${HARNESS:-${H:-}}" repo="${CBR_REPO:-}" proj slug f ne=0 ng=0 nb=0 np=0 nf=0 nw=0
  proj="${repo##*/}"; slug="${repo//\//_}"
  if [ -n "$h" ]; then
    for f in "$h/state/merge-conductor/eject-cause/${slug}_"*; do [ -f "$f" ] && ne=$((ne + 1)); done
    for f in "$h/builds/pool-$proj-"*/gate.txt "$h/builds/$proj-"*/gate.txt; do [ -f "$f" ] && ng=$((ng + 1)); done
    for f in "$h/state/selection-gate/baseline"/*/; do [ -d "$f" ] && nb=$((nb + 1)); done
    [ -r "$h/state/selection-gate/prime.tsv" ] \
      && np=$(awk -F'\t' 'NF == 3 && $3 == "red" { n++ } END { print n + 0 }' "$h/state/selection-gate/prime.tsv" 2>/dev/null)
    for f in "$h/logs/merge-conductor.log.1" "$h/logs/merge-conductor.log"; do
      [ -r "$f" ] && nf=$((nf + $(grep -cF ' PREQUEUE_FAST_LINT ' "$f" 2>/dev/null)))
    done
  fi
  nw=$(_cbr_wrappers quiet | grep -c .)
  printf 'ci-batch-red-causes-inputs: ledger_red=%s eject_files=%d gate_files=%d baseline_shas=%d prime_red=%d fastlint_lines=%d wrappers=%d\n' \
    "$lr" "$ne" "$ng" "$nb" "${np:-0}" "$nf" "${nw:-0}"
  return 0
}
