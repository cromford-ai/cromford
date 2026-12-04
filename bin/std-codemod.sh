#!/bin/bash
# bin/std-codemod.sh — find copies of a std helper in a directory and, with
# --write, replace each identical copy with a source of the std lib (#10664).
#
#   bin/std-codemod.sh <helper> <dir> [--write]
#
# The helper map is every config/std-codemod.d/*.tsv (one file per wave): a row
# is `<helper><TAB><std-file>`, for example `STAMP	log.sh`. The standard body
# is the column-0 definition in bin/lib/std/<std-file>; there is no copy here.
# STD_CODEMOD_MAP_DIR replaces the map dir (a test seam; unset in prod).
#
# It scans <dir>/*.sh, not recursive, and skips bin/lib/std/. For each file
# that defines <helper> it prints one status line:
#   identical <path>              same body after normalization
#   differs <path>                then a unified diff (std, then local body)
#   nested <path>                 an indented definition (if, function, &&)
#   multiple <path>               two or more definitions (column 0 or fallback)
#   shadow <path> <name>          the write would change which body <name> binds to
#   unresolved-source <path> <n>  line <n> sources a file it cannot resolve
#   no-source-form <path>         no lib source line to copy the form from
#   error <path>                  --write could not write the file
# and last `std-codemod: <helper> <dir> identical=N differs=N nested=N
# multiple=N shadow=N unresolved=N no-form=N written=N`.
#
# A fallback definition is `<guard> <helper> ... || <helper>() {...}`
# at any indent, where the guard is `command -v`, `declare -F` or `type` and
# names the same helper; a multi-line one ends at the first `<indent>}` line.
# It is classified like a column-0 definition, and its identical or differs
# line ends with the word `fallback`. --write keeps the guard text byte for
# byte and puts the source line after its `||`, so std is sourced only when
# the caller has no such helper. A sourced std lib also binds the other std
# names; the shadow check sees only this file's bindings, not its callers'.
#
# --write changes only `identical` files: the definition lines become one source
# line at the same place (or go, when the file sources the std lib above them).
# Every other file stays byte-identical. A second --write changes nothing.
# Exit: 0 a full pass, 1 a write failed (the pass still finished), 2 usage.
# Normalization rules and the reasons: docs/notes/2026-11-28-BH-10695-std-library.md.
set -uo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
usage() { echo "usage: bin/std-codemod.sh <helper> <dir> [--write]" >&2; exit 2; }
[ "$#" -ge 2 ] && [ "$#" -le 3 ] || usage
[ "$#" -eq 3 ] && [ "$3" != --write ] && usage
[ -d "$2" ] || { echo "std-codemod: no directory '$2'" >&2; exit 2; }
exec python3 -I - "$REPO" "${STD_CODEMOD_MAP_DIR:-$REPO/config/std-codemod.d}" "$@" <<'PY'
import difflib, glob, os, re, sys, tempfile

repo, mapdir, helper, scan_dir = sys.argv[1:5]
write = len(sys.argv) > 5 and sys.argv[5] == "--write"

def die(msg):
    print("std-codemod: " + msg, file=sys.stderr)
    sys.exit(2)

# ---- helper map -----------------------------------------------------------
std_file = None
for frag in sorted(glob.glob(os.path.join(mapdir, "*.tsv"))):
    with open(frag, encoding="utf-8") as fh:
        for raw in fh:
            row = raw.rstrip("\n")
            if not row.strip() or row.lstrip().startswith("#"):
                continue
            parts = row.split("\t")
            if len(parts) != 2 or not parts[0] or not parts[1]:
                die("bad row in %s: %r" % (frag, row))
            if parts[0] != helper:
                continue
            if std_file is not None and std_file != parts[1]:
                die("helper %s maps to %s and %s" % (helper, std_file, parts[1]))
            std_file = parts[1]
if std_file is None:
    die("unknown helper '%s' (no row in %s/*.tsv)" % (helper, mapdir))
if "/" in std_file or not std_file.endswith(".sh"):
    die("bad std file '%s' for %s" % (std_file, helper))
std_path = os.path.join(repo, "bin", "lib", "std", std_file)
if not os.path.isfile(std_path):
    die("no %s" % std_path)

# ---- shell text helpers ---------------------------------------------------
def strip_comment(line):
    """Drop a comment outside quotes. A # starts one only at the line start or
    after a blank or ; (so $#, ${x#y} and '%Y #x' survive)."""
    q = None
    i = 0
    while i < len(line):
        c = line[i]
        if q == "'":
            if c == "'":
                q = None
        elif q == '"':
            if c == "\\":
                i += 1
            elif c == '"':
                q = None
        else:
            if c == "\\":
                i += 1
            elif c in "'\"":
                q = c
            elif c == "#" and (i == 0 or line[i - 1] in " \t;"):
                return line[:i]
        i += 1
    return line

def collapse(line):
    """Collapse runs of blanks to one space, outside quotes only."""
    out, q, i, prev_sp = [], None, 0, False
    while i < len(line):
        c = line[i]
        if q is None and c in " \t":
            if not prev_sp:
                out.append(" ")
            prev_sp = True
            i += 1
            continue
        prev_sp = False
        out.append(c)
        if q == "'":
            if c == "'":
                q = None
        elif q == '"':
            if c == "\\" and i + 1 < len(line):
                out.append(line[i + 1]); i += 1
            elif c == '"':
                q = None
        else:
            if c == "\\" and i + 1 < len(line):
                out.append(line[i + 1]); i += 1
            elif c in "'\"":
                q = c
        i += 1
    return "".join(out).strip()

def brace_depth(line):
    """Net { minus } outside quotes (after the comment is gone)."""
    d, q, i = 0, None, 0
    while i < len(line):
        c = line[i]
        if q == "'":
            if c == "'":
                q = None
        elif q == '"':
            if c == "\\":
                i += 1
            elif c == '"':
                q = None
        else:
            if c == "\\":
                i += 1
            elif c in "'\"":
                q = c
            elif c == "{":
                d += 1
            elif c == "}":
                d -= 1
        i += 1
    return d

# A newline and ";" are one separator, except after these tokens, where a
# newline is just a blank (so `then\nx` and `then x` are one program).
NO_SEMI_END = re.compile(r"(?:^|\s)(?:\{|then|do|else|in|\||&&|\|\||;;|&|\()$|^(?:\{|then|do|else|in)$")

def normalize(body_lines):
    parts = []
    for ln in body_lines:
        ln = collapse(strip_comment(ln))
        if not ln:
            continue
        if ln.endswith(";") and not ln.endswith(";;"):
            ln = ln[:-1].rstrip()
        if not ln:
            continue
        parts.append(ln)
    out = ""
    for i, ln in enumerate(parts):
        out += ln
        if i < len(parts) - 1:
            if ln.endswith("\\"):
                out = out[:-1].rstrip() + " "
            elif NO_SEMI_END.search(ln):
                out += " "
            else:
                out += "; "
    return out.strip()

def def_re(name):
    n = re.escape(name)
    return re.compile(r"^(?:function\s+%s(?=[\s({])\s*(?:\(\s*\))?|%s\s*\(\s*\))\s*\{" % (n, n))

def nested_re(name):
    n = re.escape(name)
    return re.compile(r"(?:^|[\s;&|({])(?:function\s+%s(?=[\s({])|%s\s*\(\s*\)\s*\{)" % (n, n))

def fallback_re(name):
    """`<guard> <name> [redirs] || <name>() {` on a code line: the guard is
    command -v, declare -F or type, and it names the same helper."""
    n = re.escape(name)
    return re.compile(
        r"^(\s*)((?:command\s+-v|declare\s+-F|type(?:\s+-t)?)\s+%s"
        r"(?:\s+[0-9&]?>\s*/dev/null|\s+[0-9]?>&[0-9])*)\s*\|\|\s*"
        r"(?:function\s+%s(?=[\s({])\s*(?:\(\s*\))?|%s\s*\(\s*\))\s*\{" % (n, n, n))

COL0_ANY = re.compile(r"^(?:function\s+([A-Za-z_][A-Za-z0-9_:.-]*)(?=[\s({])\s*(?:\(\s*\))?|([A-Za-z_][A-Za-z0-9_:.-]*)\s*\(\s*\))\s*\{")
SRC_RE = re.compile(r"(?:^|[;&|{(]|(?:^|\s)(?:then|else|do|if|!)\s)\s*(?:\.|source)\s+(\S)")

def shell_word(line, i):
    """The shell word that starts at line[i]: blanks inside quotes, $(...),
    ${...} and backquotes do not end it; an unquoted ; | & < > or blank does."""
    stack, j = [], i
    while j < len(line):
        c = line[j]
        top = stack[-1] if stack else None
        if top == "'":
            if c == "'":
                stack.pop()
        elif c == "\\":
            j += 1
        elif top == '"' and c == '"':
            stack.pop()
        elif top == "`" and c == "`":
            stack.pop()
        elif c == "$" and j + 1 < len(line) and line[j + 1] in "({":
            stack.append(")" if line[j + 1] == "(" else "}")
            j += 1
        elif top in (")", "}") and c == top:
            stack.pop()
        elif top == ")" and c == "(":
            stack.append(")")
        elif c == '"' or (c == "'" and top != '"') or c == "`":
            stack.append(c)
        elif not stack and (c in " \t;|&<>"):
            break
        j += 1
    return line[i:j]
HEREDOC_RE = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")

def read_lines(path):
    with open(path, encoding="utf-8", errors="surrogateescape") as fh:
        return fh.read().split("\n")

def code_mask(lines):
    """True for each line that is shell code, False inside a heredoc body."""
    mask, end, strip_tabs = [], None, False
    for ln in lines:
        if end is not None:
            mask.append(False)
            if (ln.lstrip("\t") if strip_tabs else ln) == end:
                end = None
            continue
        mask.append(True)
        m = HEREDOC_RE.search(strip_comment(ln))
        if m and "<<<" not in ln:
            end = m.group(2)
            strip_tabs = "<<-" in m.group(0)
    return mask

def definitions(lines, mask):
    """[(name, start, end, body_lines)] for each column-0 definition."""
    out, i = [], 0
    while i < len(lines):
        if not mask[i]:
            i += 1; continue
        m = COL0_ANY.match(lines[i])
        if not m:
            i += 1; continue
        name = m.group(1) or m.group(2)
        head = strip_comment(lines[i])
        rest = head[m.end():]
        if brace_depth(head) <= 0:
            body = rest.rstrip()
            if body.endswith("}"):
                body = body[:-1]
            out.append((name, i, i, [body]))
            i += 1; continue
        j = i + 1
        while j < len(lines) and lines[j] != "}":
            j += 1
        if j >= len(lines):
            i += 1; continue
        out.append((name, i, j, [rest] + lines[i + 1:j]))
        i = j + 1
    return out

def fallback_defs(lines, mask, name):
    """[(prefix, start, end, body_lines)] for each fallback definition of
    <name>. prefix = the line text up to and with `||` and the blanks after
    it (indent and guard kept byte for byte). A multi-line body ends at the
    first line that is `<indent>}`; with no such line it is not a fallback."""
    out, rx, i = [], fallback_re(name), 0
    while i < len(lines):
        if not mask[i]:
            i += 1; continue
        head = strip_comment(lines[i])
        m = rx.match(mask_single_quotes(head))
        if not m:
            i += 1; continue
        indent = m.group(1)
        bar = re.compile(r"\s*\|\|\s*").match(head, m.end(2))
        prefix = head[:bar.end()]
        rest = head[m.end():]
        if brace_depth(head) <= 0:
            body = rest.rstrip()
            if body.endswith("}"):
                body = body[:-1]
            out.append((prefix, i, i, [body]))
            i += 1; continue
        j = i + 1
        while j < len(lines) and lines[j] != indent + "}":
            j += 1
        if j >= len(lines):
            i += 1; continue
        out.append((prefix, i, j, [rest] + lines[i + 1:j]))
        i = j + 1
    return out

def std_defs():
    lines = read_lines(std_path)
    return {n: normalize(b) for (n, _s, _e, b) in definitions(lines, code_mask(lines))}

STD = std_defs()
if helper not in STD:
    die("%s defines no %s at column 0" % (std_path, helper))
STD_BODY = STD[helper]

CUT = re.compile(r"^(.*)(\}|\)|\$[A-Za-z_][A-Za-z0-9_]*|\$[0-9#@*?!])/(.*)$")

def source_tail(opnd):
    o = opnd.replace('"', "").replace("'", "")
    m = re.match(r"^\$\{[A-Za-z_][A-Za-z0-9_]*:?-(.*)\}$", o)
    if m:
        o = m.group(1)   # ${OVERRIDE-default}: the default is the file in prod
    m = CUT.match(o)
    tail = m.group(3) if m else o
    if "/bin/lib/" in "/" + tail:
        tail = "bin/lib/" + ("/" + tail).split("/bin/lib/", 1)[1]
    return tail.lstrip("/")

def resolve(opnd, fdir):
    tail = source_tail(opnd)
    if not tail.endswith(".sh") or "$" in tail or "*" in tail or "?" in tail or "`" in tail:
        return None
    if os.path.isabs(tail) and os.path.isfile(tail):
        return os.path.realpath(tail)
    for base in (fdir, scan_dir, os.path.join(scan_dir, ".."), repo):
        p = os.path.join(base, tail)
        if os.path.isfile(p):
            return os.path.realpath(p)
    return None

def mask_single_quotes(line):
    """Blank the inside of each '...' outside double quotes: `then .` in a jq
    program is not a source."""
    out, q = [], None
    for c in line:
        if q == "'":
            if c == "'":
                q = None
                out.append(c)
            else:
                out.append(" ")
            continue
        if q == '"':
            if c == '"':
                q = None
        elif c in "'\"":
            q = c
        out.append(c)
    return "".join(out)

LEAD_SRC = re.compile(r"^\s*(?:\.|source)\s+")

def sources(lines, mask, fdir):
    """[(line_index, operand, resolved_path_or_None, line_starts_with_source)]"""
    out = []
    for i, ln in enumerate(lines):
        if not mask[i]:
            continue
        code = mask_single_quotes(strip_comment(ln))
        lead = LEAD_SRC.match(code)
        for m in SRC_RE.finditer(code):
            opnd = shell_word(code, m.start(1))
            starts = lead is not None and m.start(1) == lead.end()
            out.append((i, opnd, resolve(opnd, fdir), starts))
    return out

LIB_NAMES = {}
def lib_bodies(p):
    if p not in LIB_NAMES:
        try:
            lines = read_lines(p)
            LIB_NAMES[p] = {n: normalize(b) for (n, _s, _e, b) in definitions(lines, code_mask(lines))}
        except OSError:
            LIB_NAMES[p] = {}
    return LIB_NAMES[p]

STD_REAL = os.path.realpath(std_path)
STD_TAIL_RE = re.compile(r"(?:^|/)std/%s$" % re.escape(std_file))

SAFE_SUFFIX = re.compile(r"^(?:\s*2>\s*/dev/null)?(?:\s*\|\|\s*(?:exit(?:\s+[0-9]+)?|return(?:\s+[0-9]+)?|true|:))?\s*$")

def form_lines(lines, srcs):
    """(verb, blank, operand, suffix) for each line that is one plain source
    command: the source starts the line and the rest is only `2>/dev/null`
    and an `|| exit N`-style tail (a fallback source would keep the old lib)."""
    out = []
    for (i, _o, _r, starts) in srcs:
        if not starts:
            continue
        code = strip_comment(lines[i]).strip()
        m = re.match(r"^(\.|source)(\s+)", code)
        if not m:
            continue
        op = shell_word(code, m.end())
        suffix = code[m.end() + len(op):].rstrip()
        if not SAFE_SUFFIX.match(suffix):
            continue
        if re.match(r"^[\"']?\$\{[A-Za-z_][A-Za-z0-9_]*:?-", op):
            continue   # ${OVERRIDE-default}: the override would replace std too
        out.append((m.group(1), m.group(2), op, suffix))
    return out

def source_line_for(lines, srcs, fdir):
    """The new source line, in the form the file uses for its other libs."""
    forms = form_lines(lines, srcs)
    for (verb, blank, op, suffix) in forms:
        k = op.rfind("lib/")
        if k >= 0 and op[k:].replace('"', "").replace("'", "").endswith(".sh"):
            q = op[-1] if op[-1] in "'\"" else ""
            return "%s%s%sstd/%s%s%s" % (verb, blank, op[:k + 4], std_file, q, suffix)
    if os.path.basename(fdir) == "lib":
        for (verb, blank, op, suffix) in forms:
            mm = re.match(r'^(.*[)}]/)([A-Za-z0-9_.-]+\.sh)(["\']?)$', op)
            if mm:
                return "%s%s%sstd/%s%s%s" % (verb, blank, mm.group(1), std_file, mm.group(3), suffix)
    return None

def classify(path):
    """(status, extra, new_lines_or_None[, is_fallback])"""
    lines = read_lines(path)
    mask = code_mask(lines)
    defs = definitions(lines, mask)
    mine = [d for d in defs if d[0] == helper]
    fbs = fallback_defs(lines, mask, helper)
    nre = nested_re(helper)
    col0_lines = {d[1] for d in mine} | {f[1] for f in fbs}
    nested = any(mask[i] and i not in col0_lines and nre.search(strip_comment(ln))
                 for i, ln in enumerate(lines))
    if not mine and not fbs and not nested:
        return None
    if len(mine) + len(fbs) > 1:
        return ("multiple", "", None)
    if nested:
        return ("nested", "", None)
    fb = fbs[0] if fbs else None
    _n, s, e, body = fb if fb else mine[0]
    local = normalize(body)
    if local != STD_BODY:
        d = "\n".join(difflib.unified_diff(STD_BODY.split("; "), local.split("; "),
                                           "std/" + std_file, path, lineterm=""))
        return ("differs", d, None, fb is not None)
    fdir = os.path.dirname(os.path.abspath(path))
    srcs = sources(lines, mask, fdir)
    before = [x for x in srcs if x[0] < s]
    for (i, _o, r, _st) in before:
        if r is None:
            return ("unresolved-source", str(i + 1), None)
    has_std = any(r == STD_REAL or STD_TAIL_RE.search(source_tail(o)) for (_i, o, r, _st) in before)
    if not has_std:
        # The binding of each std name right after the definition must stay.
        events = []  # (line, name, body)  body None = unknown
        for (n, ds, _de, b) in defs:
            if n in STD:
                events.append((ds, n, normalize(b)))
        for (i, _o, r, _st) in srcs:
            if r is not None:
                for n, b in lib_bodies(r).items():
                    if n in STD:
                        events.append((i, n, b))
        for n in STD:
            r2 = nested_re(n)
            for i, ln in enumerate(lines):
                if mask[i] and not COL0_ANY.match(ln) and r2.search(strip_comment(ln)):
                    events.append((i, n, None))
        for n in sorted(STD):
            if n == helper:
                continue
            prior = [ev for ev in events if ev[1] == n and ev[0] < s]
            later = [ev for ev in events if ev[1] == n and ev[0] > e]
            if not prior:
                continue
            cur = max(prior, key=lambda ev: ev[0])[2]
            if cur == STD[n]:
                continue
            if later and min(later, key=lambda ev: ev[0])[2] is not None:
                continue
            return ("shadow", n, None)
        new = source_line_for(lines, before, fdir)   # a form line below may use a var set later
        if new is None:
            return ("no-source-form", "", None)
        if fb:
            new = fb[0] + new   # the guard stays: std is sourced only when the caller has none
        out = lines[:s] + [new] + lines[e + 1:]
    else:
        out = lines[:s] + lines[e + 1:]
    return ("identical", "", out, fb is not None)

def write_file(path, out):
    st = os.stat(path)
    if not st.st_mode & 0o222:
        raise PermissionError("file has no write bit")
    fd, tmp = tempfile.mkstemp(prefix=".std-codemod.", dir=os.path.dirname(os.path.abspath(path)))
    try:
        with os.fdopen(fd, "w", encoding="utf-8", errors="surrogateescape") as fh:
            fh.write("\n".join(out))
        os.chmod(tmp, st.st_mode & 0o7777)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise

counts = dict(identical=0, differs=0, nested=0, multiple=0, shadow=0, unresolved=0, **{"no-form": 0}, written=0)
key = {"unresolved-source": "unresolved", "no-source-form": "no-form"}
rc = 0
std_dir = os.path.realpath(os.path.join(repo, "bin", "lib", "std"))
for path_now in sorted(glob.glob(os.path.join(scan_dir, "*.sh"))):
    if not os.path.isfile(path_now) or os.path.dirname(os.path.realpath(path_now)) == std_dir:
        continue
    res = classify(path_now)
    if res is None:
        continue
    status, extra, out = res[:3]
    is_fb = len(res) > 3 and res[3]
    counts[key.get(status, status)] += 1
    print(("%s %s %s" % (status, path_now, extra)).rstrip() if status in ("shadow", "unresolved-source")
          else "%s %s" % (status, path_now) + (" fallback" if is_fb else ""))
    if status == "differs":
        print(extra)
    if status == "identical" and write:
        try:
            write_file(path_now, out)
            counts["written"] += 1
        except Exception as ex:
            print("error %s" % path_now)
            print("std-codemod: cannot write %s: %s" % (path_now, ex), file=sys.stderr)
            rc = 1
print("std-codemod: %s %s identical=%d differs=%d nested=%d multiple=%d shadow=%d unresolved=%d no-form=%d written=%d"
      % (helper, scan_dir, counts["identical"], counts["differs"], counts["nested"], counts["multiple"],
         counts["shadow"], counts["unresolved"], counts["no-form"], counts["written"]))
sys.exit(rc)
PY
