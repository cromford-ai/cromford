#!/bin/bash
# bin/source-pin-inventory.sh scan|table|key-comment [--write] [--root DIR]
#   [--project NAME]
# List the source-text pin suites in tests/*.sh and propose a decision for
# each (BH-11171, slice C0 of the pin cleanup #10689).
#
# A PIN is a suite whose only assertions are grep on the text of a file under
# bin/ or prompts/, not on what that file does. Code lines are the lines that
# are not blank, do not start with `#`, are outside heredoc bodies, and with
# the text of echo/printf (and the bad/fail message helpers) taken out. A
# suite is a pin when all of these hold:
#   P1 a code line names a path under bin/ or prompts/, directly or through a
#      variable bound to such a path;
#   P2 no code line runs code: no bin/ path is executed or sourced (command
#      position, after bash|sh|python3|node|env|timeout N|exec|source|.,
#      inside $( ), or through a variable bound to it), copied (cp, install,
#      ln, rsync, scratch_install_closure) or extracted to a file (awk/sed/
#      head/tail > file); no command word is a file path or an interpreter
#      (bash, sh, python3, node, perl ...); no source other than
#      tests/lib/scratch.sh and wait-for.sh; and the text of a bin/ file held
#      in a variable goes to no command but grep or a test. A suite that runs
#      any code asserts on output, not only on source text;
#   P3 at least one grep/rg line reads such a path (a file argument, a
#      herestring of a variable that holds its text, or a cat/sed/awk/head/
#      tail of it piped into grep);
#   P4 the suite sources no tests/lib/ file other than scratch.sh and
#      wait-for.sh (P2 also holds this; P4 stays as the named rule).
# The classifier errs toward "not a pin": a suite it cannot read as pure
# source text is left out, because slice C1 deletes pins.
# The decision for a pin, first match wins:
#   keep ratchet     a grep reads a whole directory (-r/-R, or a glob)
#   keep regression  a header comment line (the first SOURCE_PIN_HEADER_LINES
#                    lines) names a past failure: #NNN (3+ digits) or one of
#                    regression, incident, outage, went red, was red, broke,
#                    lesson, bug
#   keep mapping     at most SOURCE_PIN_MAPPING_MAX grep lines, all on 1 file
#   open             every other pin; cover_candidates lists the non-pin suites
#                    that execute one of its pinned bin/ files
# A keep pin with no key at all is open. The key, first found wins: bh-NNNN in
# the file name (name); a BH|PB|MK|AR|FR|OS-NNNN in a header comment (header);
# the key in the subject of the commit that added the file (commit; one git
# log pass, only when --root is a git top level); else none.
#
# VERBS
#   scan          TSV on stdout, one row per pin, sorted by path, no header:
#                 path decision reason key key_source pinned_paths cover_candidates
#                 (lists are comma-separated; an empty list is "-")
#   table         markdown `| pin | decision | reason |`, a `| --- |` line, one
#                 row per pin, then `source-pins: N pins, K keep, O open (C1 of
#                 #11171)`. Over SOURCE_PIN_TABLE_MAX_BYTES it prints nothing
#                 and exits 3.
#   key-comment   print the keep pins whose header comment does not hold their
#                 key, one path per line. With --write, insert the line
#                 `# <KEY>: source-text pin, kept (<class>) by BH-11171.` after
#                 the first header comment block of each (temp file + mv) and
#                 print the paths written. A second --write writes nothing.
#
# KNOBS (catalog/lanes.d/_lib.source-pin-inventory.knobs.d/):
#   SOURCE_PIN_HEADER_LINES (code fallback 40, 1..500), SOURCE_PIN_MAPPING_MAX
#   (code fallback 3, 1..50), SOURCE_PIN_TABLE_MAX_BYTES (code fallback 40000,
#   1..65536). With --project, the settings rows
#   lib.source-pin-inventory[.<project>].* are applied first through
#   lib_env_apply (bin/lib/lane-gate.sh) when that lib is beside this script.
#   A value out of range is rc 2, never clamped.
#
# Reads the tree and the local git history only: no network, no clock, no
# state file. Only key-comment --write writes, and only the suites it prints.
# rc: 0 ok, 1 internal error (python or git failed; stdout empty), 2 bad
# argument, bad --root or bad knob, 3 the table is over its byte cap.
set -uo pipefail
export LC_ALL=C

SOURCE_PIN_HEADER_LINES_DEFAULT=40      # knob SOURCE_PIN_HEADER_LINES
SOURCE_PIN_MAPPING_MAX_DEFAULT=3        # knob SOURCE_PIN_MAPPING_MAX
SOURCE_PIN_TABLE_MAX_BYTES_DEFAULT=40000 # knob SOURCE_PIN_TABLE_MAX_BYTES

usage() {
  echo "usage: source-pin-inventory.sh scan|table|key-comment [--write] [--root DIR] [--project NAME]" >&2
  exit 2
}
[ $# -ge 1 ] || usage
VERB=$1; shift
case "$VERB" in scan|table|key-comment) ;; *) usage ;; esac
ROOT=""; PROJECT=""; WRITE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --root)    [ $# -ge 2 ] || usage; ROOT=$2; shift 2 ;;
    --project) [ $# -ge 2 ] || usage; PROJECT=$2; shift 2 ;;
    --write)   [ "$VERB" = key-comment ] || usage; WRITE=1; shift ;;
    *)         usage ;;
  esac
done
[ -n "$ROOT" ] || ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
[ -d "$ROOT/tests" ] || { echo "source-pin-inventory: --root $ROOT has no tests/ directory" >&2; exit 2; }
ROOT=$(cd "$ROOT" && pwd -P) || exit 2

if [ -n "$PROJECT" ]; then
  [[ "$PROJECT" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || usage
  LG="$(dirname "${BASH_SOURCE[0]}")/lib/lane-gate.sh"
  if [ -r "$LG" ]; then
    # shellcheck source=/dev/null
    . "$LG" 2>/dev/null && command -v lib_env_apply >/dev/null 2>&1 && lib_env_apply source-pin-inventory "$PROJECT" >/dev/null 2>&1
  fi
fi

spi_knob() { # NAME DEFAULT MIN MAX -> prints the value, or exits 2
  local v=${!1:-$2}
  { [[ "$v" =~ ^[0-9]+$ ]] && [ "$((10#$v))" -ge "$3" ] && [ "$((10#$v))" -le "$4" ]; } \
    || { echo "source-pin-inventory: $1 must be a whole number in $3..$4: '$v'" >&2; exit 2; }
  echo $((10#$v))
}
HDR=$(spi_knob SOURCE_PIN_HEADER_LINES "$SOURCE_PIN_HEADER_LINES_DEFAULT" 1 500) || exit 2
MAPMAX=$(spi_knob SOURCE_PIN_MAPPING_MAX "$SOURCE_PIN_MAPPING_MAX_DEFAULT" 1 50) || exit 2
TBLMAX=$(spi_knob SOURCE_PIN_TABLE_MAX_BYTES "$SOURCE_PIN_TABLE_MAX_BYTES_DEFAULT" 1 65536) || exit 2

# The commit-key pass: one git log over tests/, only when ROOT is a git top
# level. A failing git log is rc 1; no repository is no commit keys. In a
# shallow clone each boundary commit "adds" every file it holds, so a file
# whose only add is a boundary commit has no commit key.
W=$(mktemp -d "${TMPDIR:-/tmp}/source-pin.XXXXXX") || exit 1
trap 'rm -rf "$W"' EXIT
: > "$W/adds"; : > "$W/shallow"
TOP=$(git -C "$ROOT" rev-parse --show-toplevel 2>/dev/null || true)
if [ -n "$TOP" ] && [ "$(cd "$TOP" && pwd -P)" = "$ROOT" ]; then
  git -C "$ROOT" -c core.quotePath=false log --diff-filter=A --name-only --format='@@%H %s' -- tests/ > "$W/adds" \
    || { echo "source-pin-inventory: git log over tests/ failed in $ROOT" >&2; exit 1; }
  SHF=$(git -C "$ROOT" rev-parse --path-format=absolute --git-path shallow) \
    || { echo "source-pin-inventory: git rev-parse --git-path shallow failed in $ROOT" >&2; exit 1; }
  [ ! -f "$SHF" ] || cp "$SHF" "$W/shallow" || exit 1
fi

python3 -I - "$VERB" "$ROOT" "$W/adds" "$HDR" "$MAPMAX" "$TBLMAX" "$WRITE" "$W/shallow" > "$W/out" <<'PY'
import os, re, shlex, sys, tempfile

verb, root, adds_path, HDR, MAPMAX, TBLMAX, WRITE, shallow_path = sys.argv[1:9]
HDR, MAPMAX, TBLMAX, WRITE = int(HDR), int(MAPMAX), int(TBLMAX), WRITE == "1"

KEY_RE = re.compile(r'\b(BH|PB|MK|AR|FR|OS)-(\d+)\b')
NAME_KEY_RE = re.compile(r'\bbh-(\d+)\b', re.I)
REF_RE = re.compile(r'(?<![\w&])#(\d{3,})\b')
FAIL_WORDS_RE = re.compile(r'\b(regressions?|incidents?|outages?|broke|lessons?|bugs?)\b|\bwent red\b|\bwas red\b', re.I)
HEREDOC_RE = re.compile(r'(?<!<)<<(?!<)(-?)\s*(["\']?)([A-Za-z_]\w*)\2')
ASSIGN_RE = re.compile(r'^\s*(?:(?:local|export|readonly)\s+|declare\s+(?:-\w+\s+)*)?([A-Za-z_]\w*)=(.*)$')
FOR_RE = re.compile(r'^\s*for\s+([A-Za-z_]\w*)\s+in\s+(.*?)(?:;\s*do\b.*)?$')
# A message text: echo/printf and the bad/fail helpers, at command position.
MSG_RE = re.compile(r'(?:(?<=^)|(?<=[;&|{(\n])|(?<=\bthen)|(?<=\bdo)|(?<=\belse))([ \t]*)(?:echo|printf|bad|fail)\b[^;&|\n]*', re.M)
PATH_RE = re.compile(r'(?<![\w.-])(bin|prompts)((?:/[\w.*?\[\]{},+@-]+)*/?)(?![\w.-])')
NOT_REPO_DIRS = {"usr", "local", "sbin", "opt", ".local", ".cargo", "venv", ".venv", "node_modules"}
READERS = {"cat", "sed", "awk", "head", "tail", "tr", "cut"}
GREPS = {"grep", "egrep", "fgrep", "rg"}
GREP_ARG_FLAGS = {"-e", "-f", "-m", "-A", "-B", "-C", "--regexp", "--file", "--max-count",
                  "--context", "--after-context", "--before-context", "-g", "--glob", "-t", "--type"}
GREP_WORD_RE = re.compile(r'\b(?:[ef]?grep|rg)\b')


def repo_path(line, m):
    """The bin/ or prompts/ path of match m when it is a repo path, else None."""
    s = m.start()
    if s > 0 and line[s - 1] == "/":
        before = line[:s - 1]
        if not before:
            return None
        c = before[-1]
        if c == '"' or c == "'":
            # "$DIR"/bin is a closed quote after a variable; "/bin/sh" is not.
            if len(before) < 2 or not (before[-2].isalnum() or before[-2] in "_}"):
                return None
        elif not (c.isalnum() or c in "_}).") or c.isspace():
            return None
        word = re.search(r'[\w.-]*$', before.rstrip("\"'")).group(0)
        if word in NOT_REPO_DIRS:
            return None
    elif not m.group(2):
        return None  # a bare word `bin` with no variable before it is not a path
    return (m.group(1) + m.group(2)).rstrip("/")


def paths_in(line):
    return [(m, p) for m in PATH_RE.finditer(line) for p in [repo_path(line, m)] if p]


SPECIAL_RE = re.compile(r"\\.|'|\"|\$\(|`|\(|\)|#")


def scan_stack(text, stack=None):
    """The open quote/substitution stack at the end of text: entries are
    (kind, offset after the opener). A top-level `#` after a blank or at the
    start ends the scan (a comment)."""
    stack = list(stack or [])
    for m in SPECIAL_RE.finditer(text):
        tok, i = m.group(0), m.start()
        top = stack[-1][0] if stack else None
        if top == "'":
            if tok == "'":
                stack.pop()
            continue
        if tok.startswith("\\"):
            continue
        if top == '"':
            if tok == '"':
                stack.pop()
            elif tok == "$(":
                stack.append(("$(", m.end()))
            elif tok == "`":
                stack.append(("`", m.end()))
            continue
        if tok == "#":
            if i == 0 or text[i - 1] in " \t\n;":
                break
        elif tok in ("'", '"'):
            stack.append((tok, m.end()))
        elif tok == "$(":
            stack.append(("$(", m.end()))
        elif tok == "`":
            if top == "`":
                stack.pop()
            else:
                stack.append(("`", m.end()))
        elif tok == "(":
            stack.append(("(", m.end()))
        elif tok == ")" and top in ("$(", "("):
            stack.pop()
    return stack


CMD_SEP_RE = re.compile(r"\\.|'|\"|\$\(|`|\(|\)|&&|\|\||[;|&{}\n!]")


def current_words(prefix):
    """The words of the simple command that the end of prefix is in."""
    start = 0
    for kind, pos in scan_stack(prefix):
        if kind in ("$(", "`", "("):
            start = pos
    seg = prefix[start:]
    # The last top-level separator of seg, quote and group aware.
    depth, q, cut = 0, None, 0
    for m in CMD_SEP_RE.finditer(seg):
        tok = m.group(0)
        if q == "'":
            if tok == "'":
                q = None
            continue
        if tok.startswith("\\"):
            continue
        if q == '"':
            if tok == '"' and depth == 0:
                q = None
            elif tok == "$(":
                depth += 1
            elif tok == ")" and depth:
                depth -= 1
            continue
        if tok in ("'", '"'):
            q = tok
        elif tok in ("$(", "("):
            depth += 1
        elif tok == ")":
            depth = max(0, depth - 1)
        elif depth == 0 and tok != "`":
            cut = m.end()
    return words_of(seg[cut:])


EXECUTORS = {"bash", "sh", "dash", "zsh", "python3", "python", "node", "deno", "perl", "ruby",
             "source", ".", "exec", "xargs", "cp", "install", "ln", "rsync",
             "scratch_install_closure"}
EXTRACTORS = {"awk", "sed", "head", "tail", "cut", "tr", "cat"}
PREFIX_WORDS = {"then", "do", "else", "if", "elif", "while", "until", "time", "!", "env",
                "timeout", "nohup", "command", "sudo", "stdbuf"}


def runs_path(code, ts, me):
    """True when the path token at code[ts:me] is run, sourced, copied into a
    scratch tree, or extracted to a file: anything but read as text."""
    words = strip_prefix(current_words(code[:ts]))
    if not words:
        return True
    first = os.path.basename(words[0].strip("\"'"))
    if first in EXECUTORS:
        return True
    if first in EXTRACTORS:
        rest = re.split(r'\|\||&&|[;|\n]', code[me:], maxsplit=1)[0]
        if re.search(r'(?<![<>&\d])>{1,2}\s*(?!/dev/null|&)\S', rest):
            return True
    return False


SEG_RE = re.compile(r"\\.|'|\"|\$\(|=\(|`|\(|\)|&&|\|\||[;|&\n]|(?<![^\s;])[{}](?=[\s;]|$)")
RUNNERS = {"bash", "sh", "dash", "zsh", "python3", "python", "node", "deno", "perl", "ruby",
           "source", ".", "scratch_install_closure"}
SAFE_HELPERS = ("scratch.sh", "wait-for.sh")


WORD_RE = re.compile(r"""(?:[^\s'"]+|'[^']*'?|"(?:\\.|[^"\\])*"?)+""")


def words_of(seg):
    """Shell words, quote aware (a quoted space or newline stays in its word)."""
    return WORD_RE.findall(seg)


def simple_commands(code):
    """The simple commands of a logical line, quote aware: a cut at each
    top-level separator and at each $( ` ( outside single quotes. The text
    after a closing ) or ` is the rest of a word, not a command."""
    out, q, last, tail, tick = [], None, 0, False, False

    def cut(m, is_tail):
        nonlocal last, tail
        if not tail:
            out.append(code[last:m.start()])
        last, tail = m.end(), is_tail

    for m in SEG_RE.finditer(code):
        tok = m.group(0)
        if q == "'":
            if tok == "'":
                q = None
            continue
        if tok.startswith("\\"):
            continue
        if tok == "`":
            tick = not tick
            cut(m, not tick)
            continue
        if q == '"':
            if tok == '"':
                q = None
            elif tok == "$(":
                cut(m, False)
            elif tok == ")":
                cut(m, True)
            continue
        if tok in ("'", '"'):
            q = tok
            continue
        cut(m, tok in (")", "=("))  # an array value is not a command
    if not tail:
        out.append(code[last:])
    return out


def strip_prefix(words):
    """Drop keywords, wrappers (env, timeout N, nohup ...), their flags and
    the variable assignments before the command word."""
    i, wrapped = 0, False
    while i < len(words):
        w = words[i].strip("\"'")
        prev = words[i - 1].strip("\"'") if i else ""
        if w in PREFIX_WORDS:
            wrapped = wrapped or w in ("env", "timeout", "nohup", "command", "sudo", "stdbuf")
        elif re.fullmatch(r'[A-Za-z_]\w*(\[[^]]*\])?\+?=.*', words[i], re.S) or re.fullmatch(r'"?\$[@*]"?', words[i]):
            pass
        elif wrapped and (w.startswith("-") or prev in ("-u", "--unset", "-k", "-s", "--signal", "-C", "--chdir")
                          or (prev == "timeout" and re.fullmatch(r'[\d.]+[smh]?', w))
                          or re.fullmatch(r'[\d.]+[smh]?', w) and prev.startswith("-")):
            pass
        else:
            break
        i += 1
    return words[i:]


def runs_code(code):
    """True when a simple command of the line runs a file or an interpreter:
    a command word that is a path, or bash/sh/python3/node/perl, or a source
    of anything but tests/lib/scratch.sh and wait-for.sh."""
    if re.match(r'^\s*(?:\.|source)\s+[^;&|]*?\blib/(?:scratch|wait-for)\.sh\b', code):
        return False
    for seg in simple_commands(code):
        words = words_of(seg)
        if not words:
            continue
        if words[0] == "command" and len(words) > 1 and words[1] in ("-v", "-V"):
            continue
        words = strip_prefix(words)
        if not words:
            continue
        first = words[0].strip("\"'")
        if "/" in first and not re.match(r'^/(usr|bin|sbin)/', first) and not first.startswith("$("):
            return True
        base = os.path.basename(first)
        if base in RUNNERS:
            if base in ("source", ".") and len(words) > 1 \
                    and os.path.basename(words[1].strip("\"'")) in SAFE_HELPERS:
                continue
            return True
    return False


TEXT_OK = GREPS | {"[", "[[", "test", "echo", "printf", "local", "export", "readonly", "declare"}


def runs_text(code, binds):
    """True when the text of a bin/ or prompts/ file, held in a variable, is
    handed to a command that is not grep or a test (jq, eval, bash -c ...):
    the suite runs the extracted code."""
    tv = {v for v, b in binds.items() if b[0] == "text"}
    if not tv or "$" not in code:
        return False
    for seg in simple_commands(code):
        refs = set(re.findall(r'\$\{?([A-Za-z_]\w*)', seg)) & tv
        if not refs:
            continue
        words = strip_prefix(words_of(seg))
        if words and os.path.basename(words[0].strip("\"'")) not in TEXT_OK:
            return True
    return False


def in_single_quotes(line, s):
    st = scan_stack(line[:s])
    return bool(st) and st[-1][0] == "'"


def token_start(line, s):
    i = s
    while i > 0 and not line[i - 1].isspace() and line[i - 1] not in ";|&(`{":
        i -= 1
    return i


JOIN_MAX = 200  # physical lines one logical line may span (a runaway quote stops here)


def code_lines(text):
    """(lineno, code) for each logical code line: backslash continuations and
    open quotes or substitutions joined (newline kept), no heredoc bodies, no
    comment lines, message text removed."""
    raw = [l.rstrip("\r") for l in text.split("\n")]
    i = 0
    while i < len(raw):
        n, first = i + 1, raw[i]
        i += 1
        st = first.strip()
        if not st or st.startswith("#"):
            continue
        line, j, stack = first, i, scan_stack(first)
        while j < len(raw) and j - i < JOIN_MAX and (line.endswith("\\") or stack):
            nxt = raw[j]
            j += 1
            if line.endswith("\\"):
                line = line[:-1] + " " + nxt.lstrip()
                stack = scan_stack(line)
            else:
                stack = scan_stack(nxt, stack) if not nxt.strip().startswith("#") or stack[-1][0] in "'\"" else stack
                line = line + "\n" + nxt
        if stack and not line.endswith("\\") and j - i >= JOIN_MAX:
            line, j = first, i  # a quote that never closes: take the line alone
        i = j
        pending = list(HEREDOC_RE.findall(line))
        yield n, MSG_RE.sub(r'\1', line)
        for dash, _q, word in pending:  # skip the heredoc bodies, in order
            while i < len(raw):
                body = raw[i]
                i += 1
                if (body.lstrip("\t") if dash else body) == word:
                    break


def header_comments(text):
    out = []
    for line in text.split("\n")[:HDR]:
        st = line.strip()
        if st.startswith("#") and not st.startswith("#!"):
            out.append(re.sub(r'^#+\s?', "", st))
    return out


WORD_END_RE = re.compile(r"\\.|'|\"|\$\(|`|\(|\)|[\s;&|]")


def first_word(rhs):
    """The value of an assignment: its first shell word, quote and
    substitution aware."""
    stack = []
    for m in WORD_END_RE.finditer(rhs):
        tok = m.group(0)
        top = stack[-1] if stack else None
        if top == "'":
            if tok == "'":
                stack.pop()
            continue
        if tok.startswith("\\"):
            continue
        if top == '"':
            if tok == '"':
                stack.pop()
            elif tok in ("$(", "`"):
                stack.append(tok)
            continue
        if tok in ("'", '"', "$(", "("):
            stack.append(tok)
        elif tok == "`":
            if top == "`":
                stack.pop()
            else:
                stack.append(tok)
        elif tok == ")":
            if top in ("$(", "("):
                stack.pop()
        elif not stack:
            return rhs[:m.start()]
    return rhs


def top_pieces(code):
    """The text between top-level ; & | and newlines, quote and substitution
    aware, each with its leading blanks and keywords removed."""
    out, stack, last = [], [], 0
    for m in WORD_END_RE.finditer(code):
        tok = m.group(0)
        top = stack[-1] if stack else None
        if top == "'":
            if tok == "'":
                stack.pop()
            continue
        if tok.startswith("\\"):
            continue
        if top == '"':
            if tok == '"':
                stack.pop()
            elif tok in ("$(", "`"):
                stack.append(tok)
            continue
        if tok in ("'", '"', "$(", "("):
            stack.append(tok)
        elif tok == "`":
            if top == "`":
                stack.pop()
            else:
                stack.append(tok)
        elif tok == ")":
            if top in ("$(", "("):
                stack.pop()
        elif not stack and tok in ";&|\n":
            out.append(code[last:m.start()])
            last = m.end()
    out.append(code[last:])
    return [re.sub(r'^\s*(?:(?:then|do|else|if|elif|while|until|!|\{|\()\s+)*', "", p) for p in out]


def bind_vars(lines):
    """var -> ("path", p) when every assignment of the variable names a bin/ or
    prompts/ path; ("text", p) when every assignment is the text of such a file
    read by cat/sed/awk/head/tail/grep. A command output is never a path. Three
    rounds resolve a variable built on another one."""
    assigns = []
    for _n, code in lines:
        if "=" not in code and "for" not in code:
            continue
        for piece in top_pieces(code):
            m = ASSIGN_RE.match(piece) or FOR_RE.match(piece)
            if m:
                assigns.append((m.group(1), first_word(m.group(2)) if m.re is ASSIGN_RE else m.group(2)))
    binds = {}
    for _ in range(3):
        seen = {}
        for var, raw in assigns:
            val = expand(raw, binds)
            b = None
            if "$(" in val or "`" in val:
                inner = re.match(r'^["\']?\$\(\s*(\w+)\b(.*)\)["\']?\s*$', val.strip(), re.S)
                if inner and (inner.group(1) in READERS or inner.group(1) in GREPS):
                    ps = [p for _m, p in paths_in(inner.group(2))]
                    b = ("text", ps[0]) if ps else None
            else:
                ps = [p for _m, p in paths_in(val)]
                b = ("path", ps[0]) if ps else None
            seen.setdefault(var, []).append(b)
        new = {v: bs[0] for v, bs in seen.items()
               if all(bs) and all(x[0] == bs[0][0] for x in bs)}
        if new == binds:
            break
        binds = new
    return binds


def expand(code, binds):
    def sub(m):
        b = binds.get(m.group(1) or m.group(2))
        if not b or b[0] != "path":
            return m.group(0)
        return "$__P/" + b[1]
    return re.sub(r'\$\{([A-Za-z_]\w*)\}|\$([A-Za-z_]\w*)', sub, code)


def split_segments(code):
    """Pipeline segments of a line, split on | ; && || outside quotes."""
    segs, cur, q, i = [], "", None, 0
    while i < len(code):
        c = code[i]
        if q:
            cur += c
            if c == q:
                q = None
        elif c in "\"'":
            q = c
            cur += c
        elif code.startswith("&&", i) or code.startswith("||", i):
            segs.append((cur, "&&")); cur = ""; i += 2; continue
        elif c in "|;":
            segs.append((cur, c)); cur = ""
        else:
            cur += c
        i += 1
    segs.append((cur, ""))
    return segs


def grep_reads(seg, binds, prev_pipe_paths):
    """(paths a grep segment reads, recursive?) or None if no grep."""
    try:
        toks = shlex.split(seg, comments=False, posix=True)
    except ValueError:
        toks = seg.split()
    gi = next((k for k, t in enumerate(toks) if os.path.basename(t) in GREPS), None)
    if gi is None:
        return None
    rec, pats, files, pattern_given, k = False, [], [], False, gi + 1
    args = toks[gi + 1:]
    j = 0
    while j < len(args):
        t = args[j]
        if t in ("<<<",) and j + 1 < len(args):
            files.append(("here", args[j + 1])); j += 2; continue
        if t.startswith("<<<"):
            files.append(("here", t[3:])); j += 1; continue
        if t.startswith("<") or t.startswith(">") or re.match(r'^\d?>', t):
            if t in ("<", ">", "2>", ">>") and j + 1 < len(args):
                if t == "<":
                    files.append(("file", args[j + 1]))
                j += 2; continue
            if t.startswith("<"):
                files.append(("file", t[1:]))
            j += 1; continue
        if t.startswith("--"):
            if t in ("--recursive", "--dereference-recursive"):
                rec = True
            if t.split("=")[0] in GREP_ARG_FLAGS and "=" not in t:
                if t in ("--regexp",):
                    pattern_given = True
                j += 2; continue
            if t.startswith("--regexp="):
                pattern_given = True
            j += 1; continue
        if t.startswith("-") and len(t) > 1:
            if re.search(r'[rR]', t.lstrip("-")) and not t.startswith("-e"):
                rec = True
            if t in GREP_ARG_FLAGS or (len(t) == 2 and t in GREP_ARG_FLAGS):
                if t == "-e" or t == "-f":
                    pattern_given = True
                j += 2; continue
            if t.startswith("-e") and len(t) > 2:
                pattern_given = True
            j += 1; continue
        if not pattern_given:
            pattern_given = True  # the first plain argument is the pattern
            j += 1; continue
        files.append(("file", t)); j += 1
    read, glob = [], False
    for kind, t in files:
        if kind == "here":
            for v in re.findall(r'\$\{?([A-Za-z_]\w*)\}?', t):
                b = binds.get(v)
                if b and b[0] == "text":
                    read.append(b[1])
            continue
        for _m, p in paths_in(t):
            read.append(p)
            if re.search(r'[*?\[]', p) or p in ("bin", "prompts") or rec:
                glob = True
    if not files:
        read.extend(prev_pipe_paths)
    return read, (glob or (rec and bool(read)))


def quick_runs(text):
    """True when a line runs code before any variable is expanded: the suite
    is not a pin, and the full analysis is not needed for the pin rule."""
    return any(runs_code(c) for _n, c in code_lines(text))


def analyse(text):
    lines = list(code_lines(text))
    binds = bind_vars(lines)
    named, execs, greps, recursive, helpers, runs = set(), set(), [], False, [], False
    for _n, raw_code in lines:
        code = expand(raw_code, binds)
        runs = runs or runs_code(code) or runs_text(code, binds)
        sm = re.match(r'^\s*(?:\.|source)\s+([^;&|\n]+)', raw_code)
        if sm and "lib/" in sm.group(1) and "bin/lib" not in sm.group(1) \
                and "$__P" not in expand(sm.group(1), binds):
            helpers.append(os.path.basename(sm.group(1).strip().strip("\"'")))
        for m, p in (paths_in(code) if ("bin" in code or "prompts" in code) else ()):
            named.add(p)
            ts = token_start(code, m.start())
            if not p.startswith("bin/") or in_single_quotes(code, m.start()) \
                    or re.match(r'[A-Za-z_]\w*=', code[ts:]):
                continue  # literal text, or a variable assignment
            if runs_path(code, ts, m.end()):
                execs.add(p)
        if not GREP_WORD_RE.search(code):
            continue
        pipe_paths = []
        for seg, sep in split_segments(code):
            g = grep_reads(seg, binds, pipe_paths)
            if g is not None and g[0]:
                greps.append(sorted(set(g[0])))
                recursive = recursive or g[1]
            pipe_paths = []
            if sep == "|":
                try:
                    st = shlex.split(seg)
                except ValueError:
                    st = seg.split()
                if st and os.path.basename(st[0]) in READERS:
                    pipe_paths = [p for _m, p in paths_in(seg)]
                    for v in re.findall(r'\$\{?([A-Za-z_]\w*)\}?', seg):
                        b = binds.get(v)
                        if b and b[0] == "text":
                            pipe_paths.append(b[1])
    for b in binds.values():
        named.add(b[1])
    extra_helpers = [h for h in helpers if h not in ("scratch.sh", "wait-for.sh")]
    is_pin = bool(named) and not execs and not runs and bool(greps) and not extra_helpers
    return {"pin": is_pin, "runs": runs, "execs": execs, "greps": greps, "recursive": recursive}


def commit_keys():
    """path -> the key in the subject of the newest commit that added it; a
    shallow boundary commit is not an add."""
    with open(shallow_path, encoding="utf-8") as fh:
        boundary = {l.strip() for l in fh if l.strip()}
    keys, subj = {}, None
    with open(adds_path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.rstrip("\n")
            if line.startswith("@@"):
                sha, _sp, subj = line[2:].partition(" ")
                if sha in boundary:
                    subj = None
                continue
            if subj is None or not re.fullmatch(r'tests/[^/]+\.sh', line) or line in keys:
                continue
            m = KEY_RE.search(subj) or re.search(r'\b(bh)-(\d+)\b', subj, re.I)
            keys[line] = "%s-%s" % (m.group(1).upper(), m.group(2)) if m else ""
    return keys


def scan():
    tdir = os.path.join(root, "tests")
    names = sorted(f for f in os.listdir(tdir) if f.endswith(".sh") and os.path.isfile(os.path.join(tdir, f)))
    ck = commit_keys()
    info, texts = {}, {}
    for f in names:
        with open(os.path.join(tdir, f), encoding="utf-8", errors="replace") as fh:
            texts[f] = fh.read()
        info[f] = None if quick_runs(texts[f]) else analyse(texts[f])
    rows = []
    for f in names:
        a = info[f]
        if not a or not a["pin"]:
            continue
        rel = "tests/" + f
        hdr = header_comments(texts[f])
        files = sorted({p for g in a["greps"] for p in g})
        nm = NAME_KEY_RE.search(f)
        hk = next((m for h in hdr for m in [KEY_RE.search(h)] if m), None)
        if nm:
            key, ks = "BH-" + nm.group(1), "name"
        elif hk:
            key, ks = "%s-%s" % (hk.group(1), hk.group(2)), "header"
        elif ck.get(rel):
            key, ks = ck[rel], "commit"
        else:
            key, ks = "", "none"
        ref = next((m.group(0) for h in hdr for m in [REF_RE.search(h)] if m), None)
        word = next((m.group(0).lower() for h in hdr for m in [FAIL_WORDS_RE.search(h)] if m), None)
        ng = len(a["greps"])
        if a["recursive"]:
            dec, reason = "keep", "ratchet: a grep reads a whole directory"
        elif ref or word:
            dec, reason = "keep", "regression: header names %s" % (ref or ("'%s'" % word))
        elif ng <= MAPMAX and len(files) == 1:
            dec, reason = "keep", "mapping: %d grep line(s) on %s" % (ng, files[0])
        else:
            dec, reason = "open", "%d grep line(s) on %d file(s)" % (ng, len(files))
        if dec == "keep" and not key:
            dec, reason = "open", "no key for a kept %s" % reason.split(":")[0]
        rows.append({"path": rel, "decision": dec, "reason": reason, "key": key or "-",
                     "key_source": ks, "pinned": files, "cover": [], "hdr": hdr, "text": texts[f]})
    # Cover candidates of an open pin: the non-pin suites that run one of its
    # pinned bin/ files. Only a suite that names such a file is analysed.
    want = {p for r in rows if r["decision"] == "open" for p in r["pinned"] if p.startswith("bin/")}
    runners = {}
    if want:
        bases = {os.path.basename(p) for p in want}
        for f in names:
            a = info[f]
            if (a and a["pin"]) or not any(b in texts[f] for b in bases):
                continue
            for p in (a or analyse(texts[f]))["execs"] & want:
                runners.setdefault(p, set()).add("tests/" + f)
    for r in rows:
        if r["decision"] == "open":
            r["cover"] = sorted({x for p in r["pinned"] for x in runners.get(p, ()) if x != r["path"]})
    return rows


def tsv(rows):
    return "".join("\t".join([r["path"], r["decision"], r["reason"], r["key"], r["key_source"],
                              ",".join(r["pinned"]) or "-", ",".join(r["cover"]) or "-"]) + "\n"
                   for r in rows)


def table(rows):
    out = ["| pin | decision | reason |", "| --- | --- | --- |"]
    for r in rows:
        pin = re.sub(r'(-test)?\.sh$', "", os.path.basename(r["path"]))
        if r["decision"] == "keep":
            dec, reason = "keep", "%s (%s)" % (r["reason"], r["key"])
        else:
            dec = "open (C1 of #11171)"
            c = [os.path.basename(x) for x in r["cover"]]
            cv = ", ".join(c[:3]) + (" (+%d more)" % (len(c) - 3) if len(c) > 3 else "") if c else "none"
            reason = "%s; key %s; cover candidates: %s" % (r["reason"], r["key"], cv)
        out.append("| %s | %s | %s |" % (pin, dec, reason.replace("|", "/")))
    k = sum(1 for r in rows if r["decision"] == "keep")
    out.append("")
    out.append("source-pins: %d pins, %d keep, %d open (C1 of #11171)" % (len(rows), k, len(rows) - k))
    return "\n".join(out) + "\n"


def key_comment(rows):
    todo = [r for r in rows if r["decision"] == "keep"
            and not any(r["key"].lower() in h.lower() for h in r["hdr"])]
    done = []
    for r in todo:
        if WRITE:
            path = os.path.join(root, r["path"])
            lines = r["text"].split("\n")
            i = 1 if lines and lines[0].startswith("#!") else 0
            while i < len(lines) and lines[i].startswith("#") and not lines[i].startswith("#!"):
                i += 1
            cls = r["reason"].split(":")[0]
            lines.insert(i, "# %s: source-text pin, kept (%s) by BH-11171." % (r["key"], cls))
            fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".spi.")
            try:
                with os.fdopen(fd, "w", encoding="utf-8", errors="surrogateescape", newline="") as fh:
                    fh.write("\n".join(lines))
                os.chmod(tmp, os.stat(path).st_mode & 0o7777)
                os.replace(tmp, path)
            except BaseException:
                if os.path.exists(tmp):
                    os.unlink(tmp)
                raise
        done.append(r["path"] + "\n")
    return "".join(done)


rows = scan()
if verb == "scan":
    sys.stdout.write(tsv(rows))
elif verb == "table":
    t = table(rows)
    if len(t.encode("utf-8")) > TBLMAX:
        sys.stderr.write("source-pin-inventory: the table is %d bytes, over SOURCE_PIN_TABLE_MAX_BYTES=%d\n"
                         % (len(t.encode("utf-8")), TBLMAX))
        sys.exit(3)
    sys.stdout.write(t)
else:
    sys.stdout.write(key_comment(rows))
PY
rc=$?
case "$rc" in
  0) cat "$W/out" ;;
  3) exit 3 ;;
  *) echo "source-pin-inventory: the scan failed (python rc $rc)" >&2; exit 1 ;;
esac
