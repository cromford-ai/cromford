#!/bin/bash
# bin/lib/ti-node-reach.sh — the .js/.mjs files a CI-run node test reaches
# (BH-10657). Sourced by bin/test-impact.sh `orphans`, never executed. No root
# default: the root is an argument.
#
# ti_node_reached <root>
#   Prints the root-relative .js/.mjs paths, one per line, sorted, that a node
#   test which CI runs imports by a relative path, directly or through ONE
#   index file. The rules:
#   - A package is a dir P with P/package.json whose scripts.test starts with
#     `node --test`, and which .github/workflows/harness-ci.yml names on a
#     `working-directory: P` line. That is "a test command CI runs".
#   - Its test files are the glob arguments of that command, expanded in P,
#     kept only when the name ends .test.js or .test.mjs.
#   - A relative specifier (`from '…'`, `import '…'`, `import('…')`,
#     `require('…')`, starting ./ or ../) resolves against the importing
#     file's dir. A target inside P is reached.
#   - A reached index.js or index.mjs reaches its own relative imports inside
#     P. No deeper.
#   No jq, no workflow file or no package prints nothing, so the caller keeps
#   the strict reading (only a shell suite reaches a file).

# _tnr_imports <file...> — `<importing file>\t<specifier>` for every relative
# specifier in the files (paths relative to the cwd).
_tnr_imports() {
  [ "$#" -gt 0 ] || return 0
  grep -HoE "(from|import|require)[[:space:]]*\(?[[:space:]]*['\"]\.\.?/[^'\"]+['\"]" -- "$@" 2>/dev/null |
    awk '{ i = index($0, ":"); f = substr($0, 1, i - 1); s = substr($0, i + 1)
           sub(/^[^'"'"'"]*['"'"'"]/, "", s); sub(/['"'"'"]$/, "", s); print f "\t" s }'
}

# _tnr_resolve <pkg> — `<file>\t<spec>` on stdin; prints each target that
# resolves inside <pkg>, normalized, one per line.
_tnr_resolve() {
  awk -F'\t' -v pkg="$1" '
    {
      d = $1; sub(/\/[^\/]*$/, "", d); if (d == $1) d = "."
      n = split(d "/" $2, a, "/"); m = 0
      for (i = 1; i <= n; i++) {
        if (a[i] == "" || a[i] == ".") continue
        if (a[i] == "..") { if (m > 0) m--; else { m = -1; break } ; continue }
        b[++m] = a[i]
      }
      if (m <= 0) next
      t = b[1]; for (i = 2; i <= m; i++) t = t "/" b[i]
      if (index(t, pkg "/") == 1 && t ~ /\.m?js$/) print t
    }'
}

ti_node_reached() {
  local root="${1:-}" wf pkg cmd w out
  local -a pkgs=() tests=() words=() idx=()
  [ -n "$root" ] && [ -d "$root" ] || return 0
  wf="$root/.github/workflows/harness-ci.yml"
  [ -r "$wf" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  mapfile -t pkgs < <(sed -nE "s/^[[:space:]]*working-directory:[[:space:]]*['\"]?([^'\"[:space:]]+)['\"]?[[:space:]]*$/\1/p" "$wf" |
                      sed 's|^\./||; s|/$||' | LC_ALL=C sort -u)
  out=$(
    cd "$root" || exit 0
    for pkg in "${pkgs[@]}"; do
      case "$pkg" in ''|/*|*..*) continue ;; esac
      [ -r "$pkg/package.json" ] || continue
      cmd=$(jq -r '.scripts.test // empty | strings' "$pkg/package.json" 2>/dev/null)
      case "$cmd" in "node --test"|"node --test "*) ;; *) continue ;; esac
      cmd=${cmd#node --test}
      cmd=${cmd%%[;&|]*}
      read -ra words <<<"$cmd"
      tests=()
      for w in "${words[@]}"; do
        case "$w" in -*) continue ;; esac
        # The glob is expanded here, in the package dir, as npm's shell would.
        while IFS= read -r f; do
          case "$f" in *.test.js|*.test.mjs) [ -f "$pkg/$f" ] && tests+=("$pkg/$f") ;; esac
        done < <(cd "$pkg" && compgen -G "$w")
      done
      [ "${#tests[@]}" -gt 0 ] || continue
      mapfile -t idx < <(_tnr_imports "${tests[@]}" | _tnr_resolve "$pkg" | LC_ALL=C sort -u)
      printf '%s\n' "${idx[@]}"
      # One hop: a reached index file reaches its own relative imports.
      mapfile -t idx < <(printf '%s\n' "${idx[@]}" | grep -E '(^|/)index\.m?js$' |
                         while IFS= read -r f; do [ -f "$f" ] && printf '%s\n' "$f"; done)
      [ "${#idx[@]}" -gt 0 ] && _tnr_imports "${idx[@]}" | _tnr_resolve "$pkg"
    done
  )
  [ -n "$out" ] && printf '%s\n' "$out" | grep . | LC_ALL=C sort -u
  return 0
}
