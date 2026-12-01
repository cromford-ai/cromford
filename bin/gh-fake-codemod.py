#!/usr/bin/env python3
"""bin/gh-fake-codemod.py — convert a suite's inline `gh` heredoc fake to the
shared route-table fake in tests/lib/gh-rest-stub.bh-10688.sh (BH-10688).

A heredoc `cat > "<dir>/gh" <<TAG … TAG` is converted only when ALL of it is a
route match plus canned output: one `case` on "$*" (or " $* ", or an alias of
"$*"), arms of echo / printf with a literal format / cat <file> / exit <n> /
a call-log line / : > <file> / touch <file>, and at most `exit <n>` after
`esac`. A file guard on a file the test writes is canned too (BH-10956), in
an arm or before the case: `[ <op> F ] && exit <n>` or `|| exit <n>` (or a
{ …; } group of canned commands that ends in exit <n>), `if [ <op> F ]; then
…; [else …;] fi`, `cat F 2>/dev/null || echo <text>` and `cat F 2>/dev/null
|| { …; exit <n>; }`, with <op> one of -f -e -s -r -d. Two more canned forms
convert (BH-11176): a call to the `restpr` REST answer helper the suite copied
onto PATH, with literal or write-time args and no redirect, and a printf arg
that is exactly "$(cat F 2>/dev/null || echo D)" with a literal D. Every other fake is
listed with the first reason it is kept, and its file is not changed. A
suite is rewritten only when EVERY gh heredoc in it converts.

Verbs:
  list    [--root DIR] [--skip-file F] [files…]
          one TSV row per inline gh heredoc: file, line, verdict, reason
  convert [--root DIR] [--skip-file F] [--max N] [--write] [--names] [files…]
          without --write: print the unified diff, change 0 files
          --names: print the candidate files only
  report  [--root DIR] [--batch F]…
          the counts for the PR body and one TEST-CHANGE line per converted
          suite (the batch files, default config/gh-fake.d/*.txt)

Python stdlib only. No network call and no model call. Exit 0 on success,
2 on a usage error, 3 when a --write fails on a file (that file is left as it
was: the new text goes to a temp file in the same dir, then a rename).
"""
import argparse
import difflib
import glob
import os
import re
import sys
import tempfile

LIB = 'gh-rest-stub.bh-10688.sh'
HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_ROOT = os.path.dirname(HERE)

START_RE = re.compile(
    r'''^(?P<ind>[ \t]*)cat[ \t]*>[ \t]*(?P<pathtxt>"[^"\n]*/gh"|[^\s"'<>;|&]*/gh)[ \t]*'''
    r'''<<(?P<dash>-?)[ \t]*(?P<tq>['"]?)(?P<tag>\w+)(?P=tq)[ \t]*$''')
# The broad count: any heredoc whose target's basename is gh, either order.
ANY_RE = re.compile(r'''cat[ \t]*>[ \t]*"?[^"\s<>;|&]*/gh"?[ \t]*<<|cat[ \t]*<<-?[ \t]*['"]?\w+['"]?[ \t]*>[ \t]*"?[^"\s<>;|&]*/gh"?[ \t]*$''')
SCRATCH_RE = re.compile(r'''^(?P<dot>\.|source)[ \t]+"(?P<dir>.*)/scratch\.sh"[ \t]*\|\|[ \t]*exit 1[ \t]*$''')
GUARD_RE = re.compile(r'''^[ \t]*\[\[?[ \t]+"\$(?:\{1:-\}|1)"[ \t]+==?[ \t]+"?api"?[ \t]+\]\]?[ \t]*\|\|[ \t]*exit[ \t]+(\d+)[ \t]*$''')
RCFILE_RE = re.compile(r'''^[ \t]*cat[ \t]+("[^"$`\\]*(?:\$\{?[A-Za-z_][A-Za-z0-9_]*\}?[^"$`\\]*)*"|[^\s"'$`\\|&;]+)[ \t]+2>[ \t]*/dev/null[ \t]*\|\|[ \t]*echo[ \t]+(\d+)[ \t]*$''')
# The inside of "$(cat F 2>/dev/null || echo D)": D one literal word (no
# leading -) or one single-quoted string.
CATOR_RE = re.compile(r'''^[ \t]*cat[ \t]+("[^"$`\\]*(?:\$\{?[A-Za-z_][A-Za-z0-9_]*\}?[^"$`\\]*)*"|[^\s"'$`\\|&;]+)[ \t]+2>[ \t]*/dev/null[ \t]*\|\|[ \t]*echo[ \t]+('[^']*'|[^\s"'$`\\|&;()<>-][^\s"'$`\\|&;()<>]*)[ \t]*$''')
NAME_RE = re.compile(r'[A-Za-z_][A-Za-z0-9_]*')
PH0 = 0xE000  # placeholders: one private-use char per write-time variable


class Keep(Exception):
    """The fake is not converted; the message is the reason."""


# ── write time ─────────────────────────────────────────────────────────────
def write_time(body, quoted, names):
    """The runtime script text of a heredoc body. A write-time $NAME becomes a
    placeholder char (its name goes in `names`), so the emitted call expands
    it in the suite exactly where the heredoc did."""
    if quoted:
        for ch in body:
            if PH0 <= ord(ch) < PH0 + 4096:
                raise Keep('private-char')
        return body
    out = []
    i, n = 0, len(body)
    while i < n:
        c = body[i]
        if c == '\\' and i + 1 < n:
            d = body[i + 1]
            if d in '$`\\':
                out.append(d)
                i += 2
                continue
            if d == '\n':
                i += 2
                continue
            out.append(c)
            i += 1
            continue
        if c == '`':
            raise Keep('write-time-cmdsubst')
        if c == '$':
            rest = body[i + 1:]
            if rest.startswith('('):
                raise Keep('write-time-cmdsubst')
            if rest.startswith('{'):
                m = re.match(r'\{([A-Za-z_][A-Za-z0-9_]*)\}', rest)
                if not m:
                    raise Keep('write-time-expr')
                name, ln = m.group(1), m.end()
            else:
                m = NAME_RE.match(rest)
                if not m:
                    if rest[:1] and rest[:1] in '*@#?$!-0123456789':
                        raise Keep('write-time-special')
                    out.append('$')
                    i += 1
                    continue
                name, ln = m.group(0), m.end()
            names.append(name)
            out.append(chr(PH0 + len(names) - 1))
            i += 1 + ln
            continue
        out.append(c)
        i += 1
    return ''.join(out)


def is_ph(ch):
    return PH0 <= ord(ch) < PH0 + 4096


# ── runtime lexer ──────────────────────────────────────────────────────────
META = set(' \t\n;&|()<>')


class Word:
    def __init__(self):
        self.parts = []  # (kind, value, quoted)
        self.start = 0
        self.end = 0

    def add(self, kind, val, quoted):
        if kind == 'lit' and self.parts and self.parts[-1][0] == 'lit' and self.parts[-1][2] == quoted:
            k, v, q = self.parts[-1]
            self.parts[-1] = (k, v + val, q)
        else:
            self.parts.append((kind, val, quoted))

    def literal(self):
        """The value when the word has no runtime expansion, else None."""
        if all(p[0] == 'lit' for p in self.parts):
            return ''.join(p[1] for p in self.parts)
        return None

    def kinds(self):
        return {p[0] for p in self.parts}


def scan_close(s, i, open_c, close_c):
    """Index just past the matching close, honoring quotes; -1 if none."""
    depth, n = 1, len(s)
    while i < n:
        c = s[i]
        if c == '\\':
            i += 2
            continue
        if c == "'":
            j = s.find("'", i + 1)
            if j < 0:
                return -1
            i = j + 1
            continue
        if c == '"':
            i += 1
            while i < n and s[i] != '"':
                i += 2 if s[i] == '\\' else 1
            i += 1
            continue
        if c == open_c:
            depth += 1
        elif c == close_c:
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return -1


def lex_dollar(s, i, w, quoted):
    """s[i] == '$'. Adds one part to w, returns the next index."""
    r = s[i + 1:i + 3]
    if r.startswith('(('):
        raise Keep('arith')
    if r.startswith('('):
        j = scan_close(s, i + 2, '(', ')')
        if j < 0:
            raise Keep('lex')
        w.add('cmdsub', s[i + 2:j - 1], quoted)
        return j
    if r.startswith('{'):
        j = s.find('}', i + 2)
        if j < 0:
            raise Keep('lex')
        inner = s[i + 2:j]
        if NAME_RE.fullmatch(inner):
            w.add('var', inner, quoted)
        elif inner in ('*', '@'):
            w.add('special', inner, quoted)
        else:
            w.add('param', inner, quoted)
        return j + 1
    if r.startswith("'") and not quoted:
        raise Keep('ansi-c-quote')
    m = NAME_RE.match(s, i + 1)
    if m:
        w.add('var', m.group(0), quoted)
        return m.end()
    if r[:1] and r[:1] in '*@#?$!-0123456789':
        w.add('special', r[:1], quoted)
        return i + 2
    w.add('lit', '$', quoted)
    return i + 1


def lex(s):
    """Tokens: ('w', Word) | ('op', text, start) | ('redir', op, fd, start)
    | ('heredoc', tagquoted, body). A comment runs to the end of its line."""
    toks, i, n = [], 0, len(s)
    pending = []  # heredoc redirs waiting for their body
    while i < n:
        c = s[i]
        if c in ' \t':
            i += 1
            continue
        if c == '\\' and i + 1 < n and s[i + 1] == '\n':
            i += 2
            continue
        if c == '#':
            while i < n and s[i] != '\n':
                i += 1
            continue
        if c == '\n':
            toks.append(('op', '\n', i))
            i += 1
            if pending:
                for tok in pending:
                    tag = tok[4]
                    lines = []
                    while True:
                        j = s.find('\n', i)
                        line = s[i:] if j < 0 else s[i:j]
                        i = n if j < 0 else j + 1
                        if line == tag:
                            break
                        if j < 0:
                            raise Keep('lex')
                        lines.append(line)
                    tok[5] = ''.join(l + '\n' for l in lines)
                pending = []
            continue
        if c == ';':
            for op in (';;&', ';;', ';&', ';'):
                if s.startswith(op, i):
                    toks.append(('op', op, i))
                    i += len(op)
                    break
            continue
        if c in '|&':
            for op in ('||', '|&', '|', '&&', '&>>', '&>', '&'):
                if s.startswith(op, i):
                    if op.startswith('&>'):
                        toks.append(['redir', op, None, i])
                    else:
                        toks.append(('op', op, i))
                    i += len(op)
                    break
            continue
        if c in '()':
            toks.append(('op', c, i))
            i += 1
            continue
        if c in '<>':
            fd = None
            if toks and toks[-1][0] == 'w' and toks[-1][1].end == i:
                lit = toks[-1][1].literal()
                if lit is not None and lit.isdigit() and all(not p[2] for p in toks[-1][1].parts):
                    fd = lit
                    toks.pop()
            for op in ('<<<', '<<-', '<<', '<&', '<>', '<', '>>', '>&', '>|', '>'):
                if s.startswith(op, i):
                    break
            i += len(op)
            if op in ('<<', '<<-'):
                while i < n and s[i] in ' \t':
                    i += 1
                m = re.match(r'''(['"]?)(\w+)\1''', s[i:])
                if not m:
                    raise Keep('lex')
                tok = ['heredoc', op, fd, i, m.group(2), None, bool(m.group(1)) or '\\' in m.group(0)]
                i += m.end()
                if op == '<<-':
                    raise Keep('indented-heredoc')
                toks.append(tok)
                pending.append(tok)
                continue
            toks.append(['redir', op, fd, i])
            continue
        # a word
        w = Word()
        w.start = i
        while i < n and s[i] not in META:
            c = s[i]
            if c == "'":
                j = s.find("'", i + 1)
                if j < 0:
                    raise Keep('lex')
                w.add('lit', s[i + 1:j], True)
                i = j + 1
            elif c == '"':
                i += 1
                buf = []
                while True:
                    if i >= n:
                        raise Keep('lex')
                    d = s[i]
                    if d == '"':
                        i += 1
                        break
                    if d == '\\' and i + 1 < n and s[i + 1] in '$`"\\\n':
                        if s[i + 1] != '\n':
                            buf.append(s[i + 1])
                        i += 2
                        continue
                    if d == '$':
                        if buf:
                            w.add('lit', ''.join(buf), True)
                            buf = []
                        i = lex_dollar(s, i, w, True)
                        continue
                    if d == '`':
                        raise Keep('backquote')
                    buf.append(d)
                    i += 1
                if buf or not w.parts:
                    w.add('lit', ''.join(buf), True)
            elif c == '\\':
                if i + 1 < n:
                    w.add('lit', s[i + 1], True)
                i += 2
            elif c == '$':
                i = lex_dollar(s, i, w, False)
            elif c == '`':
                raise Keep('backquote')
            else:
                w.add('lit', c, False)
                i += 1
        w.end = i
        toks.append(('w', w))
    if pending:
        raise Keep('lex')
    return toks


# ── parse ──────────────────────────────────────────────────────────────────
CONTROL = {'if', 'then', 'else', 'elif', 'fi', 'for', 'while', 'until', 'do',
           'done', 'select', 'function', '{', '}', '[[', ']]', '!', 'time'}
COMPUTE = {'jq', 'sed', 'awk', 'grep', 'head', 'tail', 'tr', 'cut', 'date',
           'base64', 'python3', 'python', 'node', 'wc', 'sort', 'uniq', 'ls',
           'find', 'cp', 'mv', 'rm', 'mkdir', 'sleep', 'tee', 'xargs', 'env',
           'basename', 'dirname', 'readlink', 'stat', 'seq', 'printenv', 'md5sum',
           'sha256sum', 'git', 'curl', 'gh', 'bash', 'sh', 'timeout'}


class Cmd:
    def __init__(self):
        self.start = None
        self.words = []
        self.redirs = []  # (op, fd, Word|None, heredoc-body, tagquoted)


class Case:
    def __init__(self, subject):
        self.subject = subject
        self.arms = []  # (pattern raw text, [Cmd])


class AndOr:
    """`<left> && <right>` / `<left> || <right>`, right a simple command or a
    { …; } group (a list of commands)."""
    def __init__(self, left, op, right, group):
        self.left = left
        self.op = op
        self.right = right
        self.group = group
        self.start = left.start


class If:
    """`if <test>; then <then>; [else <els>;] fi`."""
    def __init__(self, start, test, then, els):
        self.start = start
        self.test = test
        self.then = then
        self.els = els


class Parser:
    def __init__(self, toks, text):
        self.t = toks
        self.i = 0
        self.s = text

    def peek(self):
        return self.t[self.i] if self.i < len(self.t) else None

    def at_word(self, *vals):
        p = self.peek()
        return p is not None and p[0] == 'w' and p[1].literal() in vals and all(not q[2] for q in p[1].parts)

    def skip_nl(self):
        while self.peek() is not None and self.peek()[0] == 'op' and self.peek()[1] in ('\n', ';'):
            self.i += 1

    def command(self):
        """One command, up to a separator. Returns Cmd, Case, AndOr or If."""
        p = self.peek()
        if p[0] == 'op' and p[1] == '(':
            raise Keep('subshell')
        if p[0] == 'w':
            lit = p[1].literal()
            unq = all(not q[2] for q in p[1].parts)
            if lit == 'if' and unq:
                return self.if_cmd()
            if lit in CONTROL and unq:
                raise Keep('control-flow')
            if lit == 'case' and unq:
                return self.case()
        cmd = self.simple()
        p = self.peek()
        if p is not None and p[0] == 'op' and p[1] in ('&&', '||'):
            return self.and_or(cmd, p[1])
        return cmd

    def simple(self):
        """One simple command, up to a separator or an and-or operator."""
        p = self.peek()
        cmd = Cmd()
        cmd.start = p[1].start if p[0] == 'w' else p[3]
        while True:
            p = self.peek()
            if p is None:
                break
            if p[0] == 'w':
                cmd.words.append(p[1])
                self.i += 1
                nx = self.peek()
                if len(cmd.words) == 1 and nx is not None and nx[0] == 'op' and nx[1] == '(':
                    raise Keep('function')
                continue
            if p[0] in ('redir', 'heredoc'):
                self.i += 1
                if p[0] == 'heredoc':
                    cmd.redirs.append((p[1], p[2], None, p[5], p[6]))
                    continue
                tw = self.peek()
                if tw is None or tw[0] != 'w':
                    raise Keep('redirect')
                self.i += 1
                cmd.redirs.append((p[1], p[2], tw[1], None, None))
                continue
            if p[0] == 'op':
                if p[1] in ('|', '&', '|&'):
                    raise Keep('pipeline')
                break
        return cmd

    def at_list_op(self):
        p = self.peek()
        return p is not None and p[0] == 'op' and p[1] in ('&&', '||', '|', '&', '|&')

    def and_or(self, left, op):
        """`<left> && <right>` or `<left> || <right>`: right is one simple
        command or a { …; } group. A longer list stays `pipeline`."""
        self.i += 1
        while self.peek() is not None and self.peek()[0] == 'op' and self.peek()[1] == '\n':
            self.i += 1
        p = self.peek()
        if p is None or p[0] != 'w':
            raise Keep('pipeline')
        lit = p[1].literal()
        unq = all(not q[2] for q in p[1].parts)
        if lit == '{' and unq:
            self.i += 1
            right = self.commands(stop=('}',))
            if not self.at_word('}') or not right:
                raise Keep('pipeline')
            self.i += 1
            group = True
        else:
            if unq and (lit in CONTROL or lit in ('case', 'if')):
                raise Keep('pipeline')
            right = [self.simple()]
            group = False
        if self.at_list_op():
            raise Keep('pipeline')
        return AndOr(left, op, right, group)

    def if_cmd(self):
        """`if [ <op> <word> ]; then …; [else …;] fi`. The test is checked by
        the classifier; here only the shape: no elif, no `if !`, no [[ ]]."""
        start = self.peek()[1].start
        self.i += 1
        p = self.peek()
        if p is None or p[0] != 'w':
            raise Keep('control-flow')
        if p[1].literal() in CONTROL and all(not q[2] for q in p[1].parts):
            raise Keep('control-flow')
        test = self.simple()
        if self.at_list_op():
            raise Keep('control-flow')
        self.skip_nl()
        if not self.at_word('then'):
            raise Keep('control-flow')
        self.i += 1
        then = self.commands(stop=('then', 'else', 'elif', 'fi'))
        els = None
        if self.at_word('else'):
            self.i += 1
            els = self.commands(stop=('then', 'else', 'elif', 'fi'))
            if not els:
                raise Keep('control-flow')
        if not self.at_word('fi') or not then:
            raise Keep('control-flow')
        self.i += 1
        if self.at_list_op():
            raise Keep('pipeline')
        return If(start, test, then, els)

    def case(self):
        self.i += 1
        p = self.peek()
        if p is None or p[0] != 'w':
            raise Keep('lex')
        subj = p[1]
        self.i += 1
        if not self.at_word('in'):
            raise Keep('lex')
        self.i += 1
        node = Case(subj)
        while True:
            self.skip_nl()
            p = self.peek()
            if p is None:
                raise Keep('lex')
            if self.at_word('esac'):
                self.i += 1
                return node
            if p[0] == 'op' and p[1] == '(':
                self.i += 1
            first = self.peek()
            last = None
            while True:
                p = self.peek()
                if p is None:
                    raise Keep('lex')
                if p[0] == 'op' and p[1] == ')':
                    self.i += 1
                    break
                if p[0] == 'w' or (p[0] == 'op' and p[1] == '|'):
                    last = p
                    self.i += 1
                    continue
                raise Keep('pattern')
            if first is None or first[0] != 'w' or last is None or last[0] != 'w':
                raise Keep('pattern')
            raw = self.s[first[1].start:last[1].end]
            body = self.commands(arm=True)
            node.arms.append((raw, body))
            p = self.peek()
            if p is not None and p[0] == 'op' and p[1] in (';&', ';;&'):
                raise Keep('case-fallthrough')
            if p is not None and p[0] == 'op' and p[1] == ';;':
                self.i += 1
                continue
            if self.at_word('esac'):
                continue
            raise Keep('lex')

    def commands(self, arm=False, stop=()):
        out = []
        while True:
            while self.peek() is not None and self.peek()[0] == 'op' and self.peek()[1] in ('\n', ';'):
                self.i += 1
            p = self.peek()
            if p is None:
                return out
            if stop and self.at_word(*stop):
                return out
            if stop and p[0] == 'op' and p[1] in (';;', ';&', ';;&'):
                raise Keep('lex')
            if arm and ((p[0] == 'op' and p[1] in (';;', ';&', ';;&')) or self.at_word('esac')):
                return out
            if p[0] == 'op' and p[1] == ')':
                raise Keep('lex')
            out.append(self.command())


# ── classify ───────────────────────────────────────────────────────────────
def unq_glob(w):
    for kind, v, q in w.parts:
        if kind == 'lit' and not q and re.search(r'[*?\[]|^~|\{[^}]*,', v):
            return True
    return False


def literal_or_keep(w, what='runtime-var'):
    v = w.literal()
    if v is None:
        kinds = w.kinds() - {'lit'}
        if 'cmdsub' in kinds:
            raise Keep('cmdsubst')
        if 'param' in kinds:
            raise Keep('param-expr')
        raise Keep(what)
    if unq_glob(w):
        raise Keep('glob')
    return v


def file_arg(w, alias=()):
    """A file path: literal (with write-time placeholders) or a quoted runtime
    $NAME, serialized as ${NAME} for the fake's call-time expansion."""
    out = []
    for kind, v, q in w.parts:
        if kind == 'lit':
            if '$' in v:
                raise Keep('dollar-in-path')
            if not q and re.search(r'[*?\[]', v):
                raise Keep('glob')
            out.append(v)
        elif kind == 'var' and q and v not in alias:
            out.append('${%s}' % v)
        elif kind == 'cmdsub':
            raise Keep('cmdsubst')
        else:
            raise Keep('runtime-var')
    return ''.join(out)


def argv_word(w, alias):
    """(pre, post) when w is "<lit>$*<lit>" (or the alias of $*), else None."""
    parts = w.parts
    idx = [k for k, p in enumerate(parts) if p[0] != 'lit']
    if len(idx) != 1:
        return None
    kind, v, q = parts[idx[0]]
    if not q:
        return None
    if not ((kind == 'special' and v in ('*', '@')) or (kind == 'var' and v in alias)):
        return None
    pre = ''.join(p[1] for p in parts[:idx[0]])
    post = ''.join(p[1] for p in parts[idx[0] + 1:])
    return pre, post, v


def cat_or_word(w, alias):
    """(file, default) when w is exactly "$(cat F 2>/dev/null || echo D)",
    quoted, with D a literal; else None."""
    if len(w.parts) != 1 or w.parts[0][0] != 'cmdsub' or not w.parts[0][2]:
        return None
    m = CATOR_RE.match(w.parts[0][1])
    if not m:
        return None
    fw, dw = lex(m.group(1)), lex(m.group(2))
    if len(fw) != 1 or fw[0][0] != 'w' or len(dw) != 1 or dw[0][0] != 'w':
        return None
    d = dw[0][1].literal()
    # an unquoted write-time value would word-split at run time
    # (a leading - is an echo option, quoted or not)
    if d is None or d.startswith('-') or any(is_ph(ch) for k, v, q in dw[0][1].parts if not q for ch in v):
        return None
    try:
        return file_arg(fw[0][1], alias), d
    except Keep:
        return None


def fmt_escape(s):
    return s.replace('\\', '\\\\').replace('%', '%%')


def redir_kinds(cmd):
    """(stdout target, stdout mode, stderr devnull) or raise Keep."""
    out, mode, quiet = None, None, False
    for op, fd, w, hd, _ in cmd.redirs:
        if op in ('<<', '<<-'):
            continue
        tgt = w.literal() if w is not None else None
        if op == '>&' and fd in (None, '1') and tgt == '2':
            mode = 'err'
        elif op == '>' and fd == '2' and tgt == '/dev/null':
            quiet = True
        elif op in ('>', '>>', '>|') and fd in (None, '1'):
            mode = 'append' if op == '>>' else 'write'
            out = w
        else:
            raise Keep('redirect')
    return out, mode, quiet


def actions_of(cmd, alias):
    """The ghfake actions for one simple command: a list of strings, where a
    write-time placeholder char stands for its variable."""
    if isinstance(cmd, (AndOr, If)):
        return cond_actions(cmd, alias)
    if isinstance(cmd, Case):
        raise Keep('nested-case')
    if not cmd.words:
        out, mode, _ = redir_kinds(cmd)
        if mode == 'write' and not any(r[0] in ('<<', '<<-') for r in cmd.redirs):
            return ['--truncate', file_arg(out, alias)]
        raise Keep('redirect')
    w0 = cmd.words[0]
    name = w0.literal()
    if name != 'exit' and any(p[0] == 'cmdsub' for w in cmd.words for p in w.parts
                              if not (name == 'printf' and cat_or_word(w, alias))):
        raise Keep('cmdsubst')
    if name is None:
        raise Keep('runtime-command')
    if re.match(r'^[A-Za-z_][A-Za-z0-9_]*=', name) or (w0.parts and w0.parts[0][0] == 'lit'
                                                       and re.match(r'^[A-Za-z_][A-Za-z0-9_]*=', w0.parts[0][1])):
        raise Keep('assign')
    args = cmd.words[1:]
    heredocs = [r for r in cmd.redirs if r[0] in ('<<', '<<-')]
    out, mode, quiet = redir_kinds(cmd)
    if name == 'echo':
        nl = True
        if args and args[0].literal() == '-n':
            nl = False
            args = args[1:]
        elif args and args[0].literal() is not None and re.fullmatch(r'-[neE]+', args[0].literal()):
            raise Keep('echo-flags')
        if heredocs:
            raise Keep('redirect')
        if mode == 'append':
            if len(args) != 1:
                raise Keep('runtime-var')
            aw = argv_word(args[0], alias)
            if aw is None:
                raise Keep('write-file')
            if any(is_ph(ch) for ch in aw[0] + aw[1]):
                raise Keep('log-format')
            fmt = fmt_escape(aw[0]) + '%s' + fmt_escape(aw[1]) + ('\\n' if nl else '')
            return ['--log', file_arg(out, alias), fmt]
        if mode == 'write':
            raise Keep('write-file')
        text = ' '.join(literal_or_keep(a) for a in args)
        if mode == 'err':
            return ['--err' if nl else '--errn', text]
        return ['--out' if nl else '--outn', text]
    if name == 'printf':
        if heredocs:
            raise Keep('redirect')
        if args and args[0].literal() == '--':
            args = args[1:]
        if not args:
            raise Keep('printf-args')
        f = args[0].literal()
        if f is None:
            literal_or_keep(args[0])
        if f.startswith('-'):
            raise Keep('printf-flags')
        if mode in ('append', 'write') and any(cat_or_word(a, alias) for a in args):
            raise Keep('cmdsubst')
        if mode == 'append':
            if len(args) != 2:
                raise Keep('write-file')
            aw = argv_word(args[1], alias)
            if aw is None or aw[2] == '@' or aw[0] or aw[1]:
                raise Keep('write-file' if aw is None else 'log-argv')
            convs = re.findall(r'%(?:%|[^%]*?[a-zA-Z])', f)
            convs = [c for c in convs if c != '%%']
            if convs != ['%s']:
                raise Keep('log-format')
            return ['--log', file_arg(out, alias), f]
        if mode == 'write':
            raise Keep('write-file')
        acts = ['--errf' if mode == 'err' else '--printf', literal_or_keep(args[0])]
        for a in args[1:]:
            co = cat_or_word(a, alias)
            acts += ['--with-cat-or', co[0], co[1]] if co else ['--with', literal_or_keep(a)]
        return acts
    if name == 'cat':
        if mode is not None:
            raise Keep('redirect')
        if heredocs:
            if args or len(heredocs) != 1:
                raise Keep('redirect')
            body, tq = heredocs[0][3], heredocs[0][4]
            if not tq and re.search(r'[$`\\]', body):
                raise Keep('runtime-heredoc')
            return ['--outn', body]
        if len(args) != 1:
            raise Keep('stdin' if not args else 'cat-args')
        return ['--cat-q' if quiet else '--cat', file_arg(args[0], alias)]
    if name == 'exit':
        if heredocs or mode is not None:
            raise Keep('redirect')
        if len(args) != 1:
            raise Keep('exit-bare')
        a = args[0]
        lit = a.literal()
        if lit is not None and lit.isdigit():
            return ['--rc', lit]
        if len(a.parts) == 1 and a.parts[0][0] == 'cmdsub':
            m = RCFILE_RE.match(a.parts[0][1])
            if m:
                fw = lex(m.group(1))
                if len(fw) != 1 or fw[0][0] != 'w':
                    raise Keep('cmdsubst')
                return ['--rc-file', file_arg(fw[0][1], alias), m.group(2)]
            raise Keep('cmdsubst')
        raise Keep('exit-expr')
    if name in (':', 'true'):
        if args or heredocs:
            raise Keep('helper:' + name)
        if mode == 'write':
            return ['--truncate', file_arg(out, alias)]
        if mode is not None:
            raise Keep('redirect')
        return ['--true']
    if name == 'restpr':
        # the REST answer helper the suite copied onto PATH (tests/lib/rest-emit.sh)
        if cmd.redirs:
            raise Keep('redirect')
        acts = ['--restpr']
        for a in args:
            acts += ['--with', literal_or_keep(a)]
        return acts
    if name == 'touch':
        if len(args) != 1 or mode is not None or heredocs:
            raise Keep('helper:touch')
        return ['--touch', file_arg(args[0], alias)]
    if name in ('.', 'source'):
        raise Keep('source')
    if name in ('exec',):
        raise Keep('exec')
    if name in ('[', 'test'):
        raise Keep('test')
    if name in ('set', 'shift', 'export', 'local', 'read', 'eval', 'return', 'trap', 'cd', 'unset', 'declare'):
        raise Keep('builtin:' + name)
    if name in COMPUTE:
        raise Keep('computes-output:' + name)
    raise Keep('helper:' + name)


FILE_OPS = ('-f', '-e', '-s', '-r', '-d')


def file_test(cmd, alias):
    """(op, file) when cmd is `[ <op> <word> ]` with a file op; None when cmd
    is not a `[` test; Keep('cond-op') for any other `[` test."""
    if not isinstance(cmd, Cmd) or not cmd.words:
        return None
    w0 = cmd.words[0]
    if w0.literal() != '[' or any(p[2] for p in w0.parts):
        return None
    ws = cmd.words
    if cmd.redirs or ws[-1].literal() != ']':
        raise Keep('cond-op')
    if len(ws) != 4 or ws[1].literal() not in FILE_OPS or any(p[2] for p in ws[1].parts):
        raise Keep('cond-op')
    return ws[1].literal(), file_arg(ws[2], alias)


def branch_actions(cmds, alias):
    """The actions of a then/else body or a { } group: canned simple commands
    only. A nested test, if or case is `cond-nested`."""
    if any(not isinstance(c, Cmd) for c in cmds):
        raise Keep('cond-nested')
    return arm_actions(cmds, alias)


def ends_in_exit(cmds, alias):
    """True when the last command of a body is `exit <n>` (or the rc-file
    form), so the body always ends the fake."""
    return isinstance(cmds[-1], Cmd) and actions_of(cmds[-1], alias)[0] in ('--rc', '--rc-file')


def quiet_cat(cmd, alias):
    """The file of `cat <word> 2>/dev/null`, else None."""
    if not isinstance(cmd, Cmd) or not cmd.words or cmd.words[0].literal() != 'cat':
        return None
    if len(cmd.words) != 2 or any(r[0] in ('<<', '<<-') for r in cmd.redirs):
        return None
    try:
        out, mode, quiet = redir_kinds(cmd)
    except Keep:
        return None
    if mode is not None or not quiet:
        return None
    return cmd.words[1]


def cond_actions(node, alias):
    """The --if / --cat-or actions of an and-or list or an if statement."""
    if isinstance(node, If):
        t = file_test(node.test, alias)
        if t is None:
            raise Keep('control-flow')
        acts = branch_actions(node.then, alias)
        # `if` with no branch taken has rc 0, not the test's rc.
        els = branch_actions(node.els, alias) if node.els else ['--true']
        return ['--if', t[0], t[1]] + acts + ['--else'] + els + ['--fi']
    t = file_test(node.left, alias)
    if t is not None:
        acts = branch_actions(node.right, alias)
        if not ends_in_exit(node.right, alias):
            raise Keep('pipeline')
        if node.op == '&&':
            return ['--if', t[0], t[1]] + acts + ['--fi']
        return ['--if', t[0], t[1], '--else'] + acts + ['--fi']
    fw = quiet_cat(node.left, alias)
    if fw is not None and node.op == '||':
        f = file_arg(fw, alias)
        if not node.group:
            r = branch_actions(node.right, alias)
            if len(r) == 2 and r[0] == '--out':
                return ['--cat-or', f, r[1]]
            raise Keep('pipeline')
        # `cat` fails on a dir, where `[ -r ]` is true: keep a path that
        # names a dir.
        if f.endswith('/'):
            raise Keep('cat-or-group')
        acts = branch_actions(node.right, alias)
        if not ends_in_exit(node.right, alias):
            raise Keep('pipeline')
        return ['--if', '-r', f, '--cat-q', f, '--else'] + acts + ['--fi']
    raise Keep('pipeline')


def classify(body_lines, quoted):
    """(ir, names): the conversion, or raise Keep(reason)."""
    names = []
    body = ''.join(l + '\n' for l in body_lines)
    text = write_time(body, quoted, names)
    lines = text.split('\n')
    # The shebang: only bash. Another interpreter (or none) changes echo.
    first = next((l for l in lines if l.strip()), '')
    if not re.fullmatch(r'#!\s*(/bin/bash|/usr/bin/env bash)\s*', first):
        raise Keep('shebang')
    # The api guard, in the prelude only; blanked before lexing.
    guard = None
    case_line = next((k for k, l in enumerate(lines) if re.match(r'^\s*case\b', l)), len(lines))
    for k, l in enumerate(lines):
        m = GUARD_RE.match(l)
        if m:
            if k > case_line or guard is not None:
                raise Keep('test')
            guard = (k, m.group(1))
            lines[k] = ''
    text = '\n'.join(lines)
    toks = lex(text)
    cmds = Parser(toks, text).commands()

    alias = set()
    log = None
    log_at = None
    idx = 0
    # prelude: the alias A="$*" and one call-log line
    while idx < len(cmds) and isinstance(cmds[idx], Cmd):
        c = cmds[idx]
        if len(c.words) == 1 and not c.redirs:
            w = c.words[0]
            if w.parts and w.parts[0][0] == 'lit' and not w.parts[0][2]:
                m = re.fullmatch(r'([A-Za-z_][A-Za-z0-9_]*)=', w.parts[0][1])
                if m and len(w.parts) == 2 and w.parts[1][0] == 'special' and w.parts[1][1] in ('*', '@') and w.parts[1][2]:
                    alias.add(m.group(1))
                    idx += 1
                    continue
        try:
            acts = actions_of(c, alias)
        except Keep:
            break
        if acts[0] == '--log' and log is None:
            log = acts
            log_at = idx
            idx += 1
            continue
        break
    # file guards and ifs after the log line: they run before the route, so
    # every route starts with their actions.
    pre = []
    idx0 = idx
    while idx < len(cmds) and isinstance(cmds[idx], (AndOr, If)):
        pre += cond_actions(cmds[idx], alias)
        idx += 1
    if pre:
        # A case with no arm taken has rc 0, whatever the guard's rc was.
        pre.append('--true')
    rest = cmds[idx:]
    if guard is not None:
        # The shared fake logs, then applies the guard, then routes. The
        # inline one must do the same: the log line above the guard, every
        # other command below it.
        def line_of(c):
            off = c.subject.start if isinstance(c, Case) else c.start
            return text.count('\n', 0, off)
        if log is not None and line_of(cmds[log_at]) > guard[0]:
            raise Keep('prelude-order')
        if any(line_of(c) < guard[0] for c in cmds[idx0:]):
            raise Keep('prelude-order')
    cases = [k for k, c in enumerate(rest) if isinstance(c, Case)]
    if len(cases) > 1:
        raise Keep('two-cases')
    routes = []
    then_rc = None
    padded = False
    if cases:
        k = cases[0]
        if k != 0:
            # a command between the prelude and the case
            actions_of(rest[0], alias)
            raise Keep('before-case')
        node = rest[0]
        subj = node.subject
        sp = subj.parts
        if len(sp) == 1 and sp[0][0] == 'special' and sp[0][1] in ('*', '@'):
            pass
        elif len(sp) == 1 and sp[0][0] == 'var' and sp[0][1] in alias:
            pass
        elif (len(sp) == 3 and sp[0] == ('lit', ' ', True) and sp[1][0] == 'special'
              and sp[1][1] == '*' and sp[2] == ('lit', ' ', True)):
            padded = True
        else:
            raise Keep('subject')
        for raw, body_cmds in node.arms:
            if re.search(r'[$`]', raw.replace('\\$', '')):
                raise Keep('pattern-runtime')
            routes.append((raw, pre + arm_actions(body_cmds, alias)))
        after = rest[1:]
        if after:
            if len(after) > 1:
                raise Keep('after-esac')
            c = after[0]
            if isinstance(c, Case):
                raise Keep('two-cases')
            a = actions_of(c, alias)
            if a[0] != '--rc':
                raise Keep('after-esac')
            then_rc = a[1]
        if not any(re.fullmatch(r'\*', alt.strip()) for raw, _ in routes for alt in split_alts(raw)):
            routes.append(('*', list(pre)))
    else:
        routes.append(('*', pre + arm_actions(rest, alias)))
    return {'log': log, 'guard': guard[1] if guard else None, 'then': then_rc,
            'padded': padded, 'routes': routes}, names


def arm_actions(cmds, alias):
    acts, ended = [], False
    for c in cmds:
        a = actions_of(c, alias)
        if ended:
            raise Keep('dead-code')
        ended = a[0] in ('--rc', '--rc-file')
        acts += a
    return acts


def split_alts(raw):
    out, buf, i, n = [], [], 0, len(raw)
    while i < n:
        c = raw[i]
        if c == "'":
            j = raw.find("'", i + 1)
            buf.append(raw[i:j + 1])
            i = j + 1
            continue
        if c == '"':
            j = i + 1
            while j < n and raw[j] != '"':
                j += 2 if raw[j] == '\\' else 1
            buf.append(raw[i:j + 1])
            i = j + 1
            continue
        if c == '\\':
            buf.append(raw[i:i + 2])
            i += 2
            continue
        if c == '|':
            out.append(''.join(buf))
            buf = []
            i += 1
            continue
        buf.append(c)
        i += 1
    out.append(''.join(buf))
    return out


# ── emit ───────────────────────────────────────────────────────────────────
SAFE = re.compile(r'[A-Za-z0-9_./:=@%+,-]+')


def q(s, names):
    """A shell word that evaluates, in the suite, to s with each placeholder
    replaced by its variable's value."""
    if not any(is_ph(c) for c in s):
        if SAFE.fullmatch(s):
            return s
        return "'" + s.replace("'", "'\\''") + "'"
    out = ['"']
    for c in s:
        if is_ph(c):
            out.append('${%s}' % names[ord(c) - PH0])
        elif c in '\\"$`':
            out.append('\\' + c)
        else:
            out.append(c)
    out.append('"')
    return ''.join(out)


def emit(ind, pathtxt, ir, names):
    head = [ind + 'ghfake_install', pathtxt]
    if ir['log']:
        head += ['--log', q(ir['log'][1], names)]
        if ir['log'][2] != '%s\\n':
            head += ['--log-format', q(ir['log'][2], names)]
    if ir['then'] is not None:
        head += ['--then-rc', ir['then']]
    if ir['guard'] is not None:
        head += ['--api-only', ir['guard']]
    lines = [' '.join(head)]
    for raw, acts in ir['routes']:
        parts = [ind + 'ghfake_route', pathtxt]
        if ir['padded']:
            parts.append('--padded')
        parts.append(q(raw, names))
        i = 0
        while i < len(acts):
            a = acts[i]
            parts.append(a)
            arity = {'--rc-file': 2, '--log': 2, '--true': 0, '--if': 2, '--cat-or': 2,
                     '--else': 0, '--fi': 0, '--restpr': 0, '--with-cat-or': 2}.get(a, 1)
            for v in acts[i + 1:i + 1 + arity]:
                parts.append(q(v, names))
            i += 1 + arity
        lines.append(' '.join(parts))
    return lines


# ── files ──────────────────────────────────────────────────────────────────
class Heredoc:
    def __init__(self, line, end, m, body):
        self.line = line      # 0-based index of the `cat >` line
        self.end = end        # 0-based index of the terminator line
        self.m = m
        self.body = body
        self.verdict = 'keep'
        self.reason = ''
        self.out = None


def scan_file(path, skip):
    try:
        with open(path, encoding='utf-8') as fh:
            text = fh.read()
    except (OSError, UnicodeDecodeError):
        return None, []
    L = text.split('\n')
    docs = []
    i = 0
    while i < len(L):
        m = START_RE.match(L[i])
        if m:
            tag = m.group('tag')
            j = i + 1
            while j < len(L) and L[j] != tag and not (m.group('dash') and L[j].lstrip('\t') == tag):
                j += 1
            d = Heredoc(i, j, m, L[i + 1:j])
            docs.append(d)
            i = j + 1
            continue
        if ANY_RE.search(L[i]) and not L[i].lstrip().startswith('#'):
            d = Heredoc(i, i, None, [])
            d.reason = 'heredoc-shape'
            docs.append(d)
        i += 1
    rel = path
    for d in docs:
        if d.m is None:
            continue
        if skip and rel in skip:
            d.reason = 'open-pr'
            continue
        if d.m.group('dash'):
            d.reason = 'indented-heredoc'
            continue
        if d.end >= len(L):
            d.reason = 'lex'
            continue
        try:
            ir, names = classify(d.body, bool(d.m.group('tq')))
        except Keep as k:
            d.reason = str(k)
            continue
        except (IndexError, ValueError, AttributeError, TypeError):
            d.reason = 'lex'
            continue
        # The path must not be appended to or edited after the heredoc.
        ptxt = d.m.group('pathtxt')
        for k, l in enumerate(L):
            if d.line <= k <= d.end:
                continue
            if ptxt in l and (re.search(r'>>\s*' + re.escape(ptxt), l) or re.search(r'sed\s+-i', l)
                              or re.search(r'(^|[;&|]\s*)(cat|bash|sh|source|\.)\s+' + re.escape(ptxt), l)):
                d.reason = 'path-reused'
                break
        else:
            d.verdict = 'convert'
            d.reason = 'canned'
            d.out = emit(d.m.group('ind'), ptxt, ir, names)
    return text, docs


def convert_text(text, docs):
    """The new text, or None when the suite is not converted."""
    real = list(docs)
    if not real or any(d.verdict != 'convert' for d in real):
        return None
    L = text.split('\n')
    # The source line goes after the scratch line, at the top level.
    si = None
    for k, l in enumerate(L):
        if SCRATCH_RE.match(l):
            si = k
            break
    if si is None:
        return 'no-scratch-line'
    m = SCRATCH_RE.match(L[si])
    src = '%s "%s/%s" || exit 1' % (m.group('dot'), m.group('dir'), LIB)
    have = any(LIB in l and re.match(r'^\s*(\.|source)\s', l) for l in L)
    new = []
    drop = set()
    repl = {}
    for d in real:
        repl[d.line] = d.out
        for k in range(d.line + 1, d.end + 1):
            drop.add(k)
        ptxt = d.m.group('pathtxt')
        # its own chmod line, when it names only this path
        k = d.end + 1
        if k < len(L) and re.fullmatch(r'\s*chmod\s+(\+x|755|0755|u\+x|a\+x)\s+' + re.escape(ptxt) + r'\s*', L[k]):
            drop.add(k)
    for k, l in enumerate(L):
        if k in drop:
            continue
        if k in repl:
            new.extend(repl[k])
            continue
        new.append(l)
        if k == si and not have:
            new.append(src)
    return '\n'.join(new)


def suite_files(root, files):
    if files:
        return list(files)
    out = sorted(glob.glob(os.path.join(root, 'tests', '*.sh'))) + sorted(glob.glob(os.path.join(root, 'tests', 'mc', '*.sh')))
    return out


def relpath(p, root):
    a = os.path.abspath(p)
    r = os.path.abspath(root)
    return os.path.relpath(a, r) if a.startswith(r + os.sep) else p


def read_skip(path):
    if not path:
        return set()
    try:
        with open(path) as fh:
            return {l.strip() for l in fh if l.strip()}
    except OSError:
        print('gh-fake-codemod: cannot read skip file %s' % path, file=sys.stderr)
        sys.exit(2)


def each_suite(args):
    skip = read_skip(getattr(args, 'skip_file', None))
    for f in suite_files(args.root, args.files):
        rel = relpath(f, args.root)
        text, docs = scan_file(f, skip if rel in skip or f in skip else None)
        if text is None:
            continue
        if skip and (rel in skip or f in skip):
            for d in docs:
                d.verdict, d.reason, d.out = 'keep', 'open-pr', None
        yield f, rel, text, docs


def cmd_list(args):
    for f, rel, text, docs in each_suite(args):
        for d in docs:
            print('%s\t%d\t%s\t%s' % (rel, d.line + 1, d.verdict, d.reason))
    return 0


def candidates(args):
    out = []
    for f, rel, text, docs in each_suite(args):
        if not docs:
            continue
        new = convert_text(text, docs)
        if new is None or new == 'no-scratch-line':
            continue
        out.append((f, rel, text, new))
    out.sort(key=lambda x: x[1])
    if args.max is not None:
        out = out[:args.max]
    return out


def cmd_convert(args):
    rc = 0
    for f, rel, text, new in candidates(args):
        if args.names:
            print(rel)
            continue
        if not args.write:
            sys.stdout.writelines(difflib.unified_diff(
                text.splitlines(True), (new).splitlines(True), 'a/' + rel, 'b/' + rel))
            continue
        d = os.path.dirname(os.path.abspath(f))
        tmp = None
        try:
            mode = os.stat(f).st_mode
            fd, tmp = tempfile.mkstemp(prefix='.gh-fake-codemod.', dir=d)
            with os.fdopen(fd, 'w', encoding='utf-8') as fh:
                fh.write(new)
            os.chmod(tmp, mode & 0o7777)
            os.replace(tmp, f)
            print('converted %s' % rel)
        except OSError as e:
            print('gh-fake-codemod: cannot write %s: %s' % (rel, e), file=sys.stderr)
            if tmp and os.path.exists(tmp):
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
            rc = 3
    return rc


def has_inline(text):
    return any(START_RE.match(l) or (ANY_RE.search(l) and not l.lstrip().startswith('#')) for l in text.split('\n'))


def cmd_report(args):
    batches = args.batch or sorted(glob.glob(os.path.join(args.root, 'config', 'gh-fake.d', '*.txt')))
    conv = []
    for b in batches:
        try:
            with open(b) as fh:
                conv += [l.strip() for l in fh if l.strip() and not l.startswith('#')]
        except OSError:
            print('gh-fake-codemod: cannot read batch %s' % b, file=sys.stderr)
            return 2
    after = 0
    reasons = {}
    for f, rel, text, docs in each_suite(args):
        if has_inline(text):
            after += 1
        for d in docs:
            if d.verdict == 'keep':
                reasons[d.reason] = reasons.get(d.reason, 0) + 1
    still = [c for c in conv if os.path.exists(os.path.join(args.root, c))
             and has_inline(open(os.path.join(args.root, c), encoding='utf-8').read())]
    if still:
        for c in still:
            print('gh-fake-codemod: batch file %s still has an inline gh fake' % c, file=sys.stderr)
        return 1
    print('suites with an inline gh fake: %d -> %d' % (after + len(conv), after))
    print('converted (batch files): %d' % len(conv))
    print('kept heredocs by reason:')
    for r, n in sorted(reasons.items(), key=lambda x: (-x[1], x[0])):
        print('  %s\t%d' % (r, n))
    for c in conv:
        print('TEST-CHANGE: %s: inline gh fake replaced by tests/lib/%s ghfake_*; assertions unchanged; equivalence row in the PR body' % (c, LIB))
    return 0


def main(argv):
    ap = argparse.ArgumentParser(prog='gh-fake-codemod.py', description=__doc__.split('\n')[0])
    sub = ap.add_subparsers(dest='verb')
    for v in ('list', 'convert', 'report'):
        p = sub.add_parser(v)
        p.add_argument('--root', default=DEFAULT_ROOT)
        if v in ('list', 'convert'):
            p.add_argument('--skip-file')
            p.add_argument('files', nargs='*')
        if v == 'convert':
            p.add_argument('--max', type=int)
            p.add_argument('--write', action='store_true')
            p.add_argument('--names', action='store_true')
        if v == 'report':
            p.add_argument('--batch', action='append')
            p.set_defaults(files=[], skip_file=None)
    try:
        args = ap.parse_args(argv)
    except SystemExit as e:
        return 2 if e.code else 0
    if args.verb is None:
        ap.print_usage(sys.stderr)
        return 2
    return {'list': cmd_list, 'convert': cmd_convert, 'report': cmd_report}[args.verb](args)


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
