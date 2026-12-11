#!/bin/bash
# bin/std-codemod.sh — find copies of a std helper in a directory and, with
# --write, replace each identical copy with a source of the std lib (#10664).
#
#   bin/std-codemod.sh <helper> <dir> [--write]
#   bin/std-codemod.sh <pattern> <dir> [--write]     (rename mode, below)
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
#
# RENAME MODE (BH-10699, wave 4). A map row with 3 columns
# `<pattern><TAB><std-file><TAB><std-name>`, for example `*_int	int.sh	std_is_int`,
# makes <helper> a pattern key: `bin/std-codemod.sh '*_int' <dir> [--write]`.
# The std body is the column-0 definition of <std-name> in bin/lib/std/<std-file>.
# Each name that matches the pattern (fnmatch) and has a definition on a code
# line is classified with the rules above; the std name itself is left to
# helper mode. Status lines carry the name: `identical <path> <name>[ fallback]`,
# `differs <path> <name>`, `nested|multiple|no-source-form <path> <name>`. More:
#   external <path> <name> <file>  another tracked file (git grep in the work
#                                  tree of <path>; not *.md, not docs/) has the
#                                  word <name>; "?" when git cannot answer
#   rename-unsafe <path> <name> <n> line <n> is a heredoc body line with <name>
#   shadow <path> <std-name>       the file defines <std-name> itself, or
#                                  sources a lib that defines it with another body
# --write on `identical`: the definition goes as above, and every whole word
# <name> on a code line becomes <std-name> (a word boundary is any char that is
# not [A-Za-z0-9_.:-]; a fallback guard is renamed too, so it guards the std
# name). With no source form to copy, a file in a dir named lib, or under one,
# gets `. "$(dirname "${BASH_SOURCE[0]}")/<rel>/std/<std-file>" || return 1`
# when that std file exists. Two names in one file are applied in turn. The
# summary is `std-codemod: <key> <dir> identical=N differs=N nested=N
# multiple=N shadow=N unresolved=N no-form=N external=N unsafe=N written=N
# renamed=N` (renamed = the words renamed in written files). Helper-mode output
# does not change.
# Normalization rules and the reasons: docs/notes/2026-11-28-BH-10695-std-library.md.
set -uo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
usage() { echo "usage: bin/std-codemod.sh <helper|pattern> <dir> [--write]" >&2; exit 2; }
[ "$#" -ge 2 ] && [ "$#" -le 3 ] || usage
[ "$#" -eq 3 ] && [ "$3" != --write ] && usage
[ -d "$2" ] || { echo "std-codemod: no directory '$2'" >&2; exit 2; }
exec python3 -I - "$REPO" "${STD_CODEMOD_MAP_DIR:-$REPO/config/std-codemod.d}" "$@" <<'PY'
import difflib, fnmatch, glob, os, re, subprocess, sys, tempfile

repo, mapdir, helper, scan_dir = sys.argv[1:5]
write = len(sys.argv) > 5 and sys.argv[5] == "--write"

def die(msg):
    print("std-codemod: " + msg, file=sys.stderr)
    sys.exit(2)

# ---- helper map -----------------------------------------------------------
# A row is `<helper> <std-file>` (helper mode) or `<pattern> <std-file>
# <std-name>` (rename mode, BH-10699). <key> is matched against column 0.
std_file = None
std_name = None
for frag in sorted(glob.glob(os.path.join(mapdir, "*.tsv"))):
    with open(frag, encoding="utf-8") as fh:
        for raw in fh:
            row = raw.rstrip("\n")
            if not row.strip() or row.lstrip().startswith("#"):
                continue
            parts = row.split("\t")
            if len(parts) not in (2, 3) or not all(parts):
                die("bad row in %s: %r" % (frag, row))
            if parts[0] != helper:
                continue
            new_name = parts[2] if len(parts) == 3 else None
            if std_file is not None and (std_file, std_name) != (parts[1], new_name):
                die("helper %s maps to %s and %s" % (helper, " ".join(filter(None, (std_file, std_name))),
                                                     " ".join(parts[1:])))
            std_file, std_name = parts[1], new_name
rename = std_name is not None
if not rename:
    std_name = helper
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
if std_name not in STD:
    die("%s defines no %s at column 0" % (std_path, std_name))
STD_BODY = STD[std_name]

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
    if rename:
        # Rename mode only: a file in a dir named lib, or under one, with no
        # form to copy, gets the lib form relative to its own dir, when
        # <that lib>/std/<std-file> exists.
        d = fdir
        while os.path.basename(d) != "lib" and os.path.dirname(d) != d:
            d = os.path.dirname(d)
        if os.path.basename(d) == "lib" and os.path.isfile(os.path.join(d, "std", std_file)):
            rel = os.path.relpath(os.path.join(d, "std", std_file), fdir)
            return '. "$(dirname "${BASH_SOURCE[0]}")/%s" || return 1' % rel
    return None

def word_re(name):
    """<name> as a whole word: the char before and after is not [A-Za-z0-9_.:-]."""
    return re.compile(r"(?<![A-Za-z0-9_.:-])%s(?![A-Za-z0-9_.:-])" % re.escape(name))

GIT_ROOT = {}
def git_root(fdir):
    if fdir not in GIT_ROOT:
        try:
            r = subprocess.run(["git", "-c", "safe.directory=*", "-C", fdir, "rev-parse", "--show-toplevel"],
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, universal_newlines=True)
            GIT_ROOT[fdir] = r.stdout.strip() if r.returncode == 0 and r.stdout.strip() else None
        except OSError:
            GIT_ROOT[fdir] = "?"
    return GIT_ROOT[fdir]

def external_use(path, name):
    """The first tracked file (not *.md, not docs/) other than <path> that has
    the word <name>; "?" when git cannot answer; None when there is none or
    <path> is in no git work tree."""
    fdir = os.path.dirname(os.path.abspath(path))
    root = git_root(fdir)
    if root is None:
        return None
    if root == "?":
        return "?"
    try:
        r = subprocess.run(["git", "-c", "safe.directory=*", "-C", root, "grep", "-l", "-I", "-w", "-F",
                            "-e", name, "--", ".", ":(exclude)*.md", ":(exclude)docs/"],
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, universal_newlines=True)
    except OSError:
        return "?"
    if r.returncode == 1:
        return None
    if r.returncode != 0:
        return "?"
    me = os.path.realpath(path)
    wre = word_re(name)
    for rel in r.stdout.splitlines():
        p = os.path.join(root, rel)
        if os.path.realpath(p) == me:
            continue
        try:
            if any(wre.search(ln) for ln in read_lines(p)):
                return rel
        except OSError:
            return rel
    return None

def classify(path, lines, helper):
    """(status, extra, new_lines_or_None[, is_fallback[, renamed]]). In helper
    mode <helper> is the helper; in rename mode it is the local name."""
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
    if rename:
        wre = word_re(helper)
        for i, ln in enumerate(lines):
            if not mask[i] and wre.search(ln):
                return ("rename-unsafe", str(i + 1), None)
        other = external_use(path, helper)
        if other is not None:
            return ("external", other, None)
        sre = nested_re(std_name)
        if any(mask[i] and sre.search(strip_comment(ln)) for i, ln in enumerate(lines)):
            return ("shadow", std_name, None)
        for (_i, _o, r, _st) in srcs:
            if r is not None and r != STD_REAL and lib_bodies(r).get(std_name, STD_BODY) != STD_BODY:
                return ("shadow", std_name, None)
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
    renamed = 0
    if rename:
        wre = word_re(helper)
        omask = code_mask(out)
        for i, ln in enumerate(out):
            if omask[i]:
                out[i], n = wre.subn(std_name, ln)
                renamed += n
    return ("identical", "", out, fb is not None, renamed)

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

# ---- rename mode (BH-10699) -------------------------------------------------
ANY_DEF = re.compile(r"(?:^|[\s;&|({])(?:function\s+([A-Za-z_][A-Za-z0-9_:.-]*)(?=[\s({])|([A-Za-z_][A-Za-z0-9_:.-]*)\s*\(\s*\)\s*\{)")

def candidates(lines):
    """Names that match the pattern and have a definition of any shape on a
    code line, in the order of their first definition. The std name itself is
    left to helper mode."""
    seen, mask = [], code_mask(lines)
    for i, ln in enumerate(lines):
        if not mask[i]:
            continue
        for m in ANY_DEF.finditer(strip_comment(ln)):
            n = m.group(1) or m.group(2)
            if n != std_name and n not in seen and fnmatch.fnmatchcase(n, helper):
                seen.append(n)
    return seen

if rename:
    counts.update(external=0, unsafe=0, renamed=0)
    key.update({"rename-unsafe": "unsafe"})
    for path_now in sorted(glob.glob(os.path.join(scan_dir, "*.sh"))):
        if not os.path.isfile(path_now) or os.path.dirname(os.path.realpath(path_now)) == std_dir:
            continue
        lines = read_lines(path_now)
        changed, nren = False, 0
        for name in candidates(lines):
            res = classify(path_now, lines, name)
            if res is None:
                continue
            status, extra = res[:2]
            is_fb = len(res) > 3 and res[3]
            counts[key.get(status, status)] += 1
            if status in ("shadow", "unresolved-source"):
                print("%s %s %s" % (status, path_now, extra))
            elif status in ("external", "rename-unsafe"):
                print("%s %s %s %s" % (status, path_now, name, extra))
            else:
                print("%s %s %s" % (status, path_now, name) + (" fallback" if is_fb else ""))
            if status == "differs":
                print(extra)
            if status == "identical":
                lines, changed, nren = res[2], True, nren + res[4]
        if changed and write:
            try:
                write_file(path_now, lines)
                counts["written"] += 1
                counts["renamed"] += nren
            except Exception as ex:
                print("error %s" % path_now)
                print("std-codemod: cannot write %s: %s" % (path_now, ex), file=sys.stderr)
                rc = 1
    print("std-codemod: %s %s identical=%d differs=%d nested=%d multiple=%d shadow=%d unresolved=%d no-form=%d "
          "external=%d unsafe=%d written=%d renamed=%d"
          % (helper, scan_dir, counts["identical"], counts["differs"], counts["nested"], counts["multiple"],
             counts["shadow"], counts["unresolved"], counts["no-form"], counts["external"], counts["unsafe"],
             counts["written"], counts["renamed"]))
    sys.exit(rc)

for path_now in sorted(glob.glob(os.path.join(scan_dir, "*.sh"))):
    if not os.path.isfile(path_now) or os.path.dirname(os.path.realpath(path_now)) == std_dir:
        continue
    res = classify(path_now, read_lines(path_now), helper)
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
