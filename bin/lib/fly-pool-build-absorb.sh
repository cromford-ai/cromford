#!/bin/bash
# bin/lib/fly-pool-build-absorb.sh — absorb seam for bin/fly-pool-build.sh
# --absorb (BH-7454). Sourced, never executed. --absorb returns fpb_absorb's rc.
# owner: BH-7454.3 (issue #7544, absorb), built by BH-8741.
#
# fpb_absorb — move a hand edit of bin/fly-pool.sh back into the fragments.
#   old = the render of config/fly-pool.d/, new = bin/fly-pool.sh. Each hunk of
#   `diff old new` goes to the fragment that holds its FIRST old line. An
#   insertion after old line L goes to the fragment that holds L (after line 0:
#   the first fragment), so an insertion at a boundary goes to the earlier
#   fragment. Works with any number of fragments.
#
# rc 0  absorbed (or already in sync, nothing written), and --check passes
# rc 1  refused, nothing written: a change or delete hunk that spans two
#       fragments, a hunk that would empty a fragment, conflict markers in
#       bin/fly-pool.sh, bin/fly-pool.sh or a fragment without a final newline,
#       or a new fragment that fails bash -n. Also the --check rc after a write.
# rc 2  a malformed fragment set, or no bin/fly-pool.sh
#
# Only the changed fragments are rewritten: each is cut into a temp file in
# bin/ (registered in FPB_TMP, so the EXIT trap removes it), every cut passes
# bash -n before the first mv, then chmod --reference + mv per fragment.
# Needs fpb_root, fpb_fragments, fpb_validate and fpb_render.

fpb_ab_refuse() { echo "fly-pool-build: --absorb: $*; nothing written" >&2; return 1; }

# fpb_ab_plan <counts> <diff-file> -> one `<index> <new-start> <new-end>` line
#   per changed fragment (1-based index into the fragment list), or rc 1 with
#   the reason on stdout as `SPAN <l1> <l2> <i> <j>`, `EMPTY <i>` or `BAD <hdr>`.
fpb_ab_plan() {
  awk -v counts="$1" '
    BEGIN {
      nf = split(counts, n, " "); s = 1
      for (i = 1; i <= nf; i++) { st[i] = s; en[i] = s + n[i] - 1; s += n[i]; d[i] = 0; ch[i] = 0 }
    }
    function own(l,   i) { for (i = 1; i <= nf; i++) if (l >= st[i] && l <= en[i]) return i; return 0 }
    function lo(r,   p) { split(r, p, ","); return p[1] + 0 }
    function hi(r,   p, k) { k = split(r, p, ","); return (k > 1 ? p[2] : p[1]) + 0 }
    bad { next }
    /^[0-9]+(,[0-9]+)?[acd][0-9]+(,[0-9]+)?$/ {
      match($0, /[acd]/); op = substr($0, RSTART, 1)
      l = substr($0, 1, RSTART - 1); r = substr($0, RSTART + 1)
      L1 = lo(l); L2 = hi(l); R1 = lo(r); R2 = hi(r)
      if (op == "a") {
        o = (L1 == 0) ? 1 : own(L1)
        dl = R2 - R1 + 1
      } else {
        o = own(L1); o2 = own(L2)
        if (o != o2) { print "SPAN", L1, L2, o, o2; bad = 1; next }
        dl = (op == "c" ? R2 - R1 + 1 : 0) - (L2 - L1 + 1)
      }
      if (o == 0) { print "BAD", $0; bad = 1; next }
      d[o] += dl; ch[o] = 1
    }
    END {
      if (bad) exit 1
      off = 0
      for (i = 1; i <= nf; i++) {
        ns = st[i] + off; nl = n[i] + d[i]; off += d[i]
        if (!ch[i]) continue
        if (nl <= 0) { print "EMPTY", i; exit 1 }
        print i, ns, ns + nl - 1
      }
    }' "$2"
}

fpb_absorb() {
  local root target list f old dif plan rc i ns ne tmp err counts=""
  local -a frags=() cuts=() dests=()
  root=$(fpb_root)
  target="$root/bin/fly-pool.sh"
  fpb_validate "$root" || return $?
  [ -f "$target" ] || { echo "fly-pool-build: --absorb: no bin/fly-pool.sh in $root" >&2; return 2; }
  list=$(fpb_fragments "$root") || return $?
  while IFS= read -r f; do frags+=("$f"); done <<< "$list"
  old=$(mktemp) || return 2
  FPB_TMP+=("$old")
  fpb_render "$old" "$root" || return $?
  cmp -s "$old" "$target" && return 0
  if grep -Eq '^(<<<<<<<|>>>>>>>)( |$)' "$target"; then
    fpb_ab_refuse "bin/fly-pool.sh holds conflict markers; settle the merge first"; return 1
  fi
  [ -z "$(tail -c1 "$target")" ] || { fpb_ab_refuse "bin/fly-pool.sh does not end in a newline"; return 1; }
  for f in "${frags[@]}"; do
    [ -z "$(tail -c1 "$f")" ] || { fpb_ab_refuse "${f##*/} does not end in a newline"; return 1; }
    counts="$counts $(wc -l < "$f")"
  done
  dif=$(mktemp) || return 2
  FPB_TMP+=("$dif")
  diff "$old" "$target" > "$dif"; rc=$?
  [ "$rc" = 1 ] || { fpb_ab_refuse "diff failed (rc $rc)"; return 1; }
  if ! plan=$(fpb_ab_plan "$counts" "$dif"); then
    set -- $plan
    case "${1:-}" in
      SPAN)  fpb_ab_refuse "a hunk on old lines $2-$3 spans fragments ${frags[$(($4 - 1))]##*/} and ${frags[$(($5 - 1))]##*/}; move it by hand (config/fly-pool.d/README.md)" ;;
      EMPTY) fpb_ab_refuse "the edit would empty ${frags[$(($2 - 1))]##*/}; delete that fragment by hand" ;;
      *)     fpb_ab_refuse "cannot map the diff onto the fragments: $plan" ;;
    esac
    return 1
  fi
  while read -r i ns ne; do
    [ -n "$i" ] || continue
    f=${frags[$((i - 1))]}
    tmp=$(mktemp "$root/bin/.fly-pool.sh.absorb.XXXXXX") || return 2
    FPB_TMP+=("$tmp")
    sed -n "${ns},${ne}p" "$target" > "$tmp" || return 1
    if ! err=$(bash -n "$tmp" 2>&1); then
      fpb_ab_refuse "the edit makes ${f##*/} fail bash -n: $(head -1 <<<"$err")"; return 1
    fi
    cuts+=("$tmp"); dests+=("$f")
  done <<< "$plan"
  for i in "${!cuts[@]}"; do
    chmod --reference="${dests[$i]}" "${cuts[$i]}" && mv -f "${cuts[$i]}" "${dests[$i]}" || return 1
    echo "fly-pool-build: --absorb: wrote ${dests[$i]#"$root"/}" >&2
  done
  # The --check path: validate, render, compare.
  fpb_validate "$root" || return $?
  fpb_render "$old" "$root" || return $?
  cmp -s "$old" "$target" || { echo "fly-pool-build: --absorb: the fragments do not reproduce bin/fly-pool.sh after the write" >&2; return 1; }
  return 0
}
