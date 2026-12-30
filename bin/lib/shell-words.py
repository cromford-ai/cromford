#!/usr/bin/env python3
"""bin/lib/shell-words.py: a shell command string -> the simple commands in it.

bin/iron-law-guard.sh judges these records and never the command text (BH-11952).
It evaluates nothing, reads no file and starts no process.

  usage: python3 -I -S bin/lib/shell-words.py [--nul] < command-text
  exit:  0 = records on stdout. 3 = the text cannot be parsed (open quote, open
         `$(`, stray `)`, too deep), and stdout is empty.

One JSON object per line, in execution order. `kind` is one of:
  cmd       a simple command. `words` are the values after quote removal, with
            wrappers (sudo, env, timeout, npx, bash <script>, ...) taken off and
            named in `via`. `cmd` is the command name with the directory, the
            package scope and the @version cut off, and `cmd_flags` its flags.
  interp    a python/node/perl/ruby/awk call. `text` is its program text.
  for       `for NAME in WORDS`.
  unparsed  a nested shell text (`bash -c`, a heredoc body) that does not parse.
  enter/leave   the edges of a subshell, so a `cd` in it does not leak out.
Each word has one string in `flags`: g = unquoted glob, b = unquoted brace that
was not expanded (a `{a..b}` range), v = an expansion this parser cannot
resolve. A `v` word keeps the source text of the expansion. Comma braces are
expanded into separate words, as bash does. `$NAME` is resolved only when the
text assigns NAME once, to a literal, before the use.

--nul prints the same records as NUL-terminated fields, for bash `mapfile -d ''`:
  kind cmd cmd_flags  N (word flags)*N  N env*N  N (op target flags)*N  stdin text
where `stdin` is 1 when the command has a heredoc or a here-string. For a `cmd`
record `text` is: what a psql/mysql/mongosh/prisma call connects to and whether
it only reads (see "database clients"), and for gh its literal stdin.
"""
import os
import re
import sys



def knob(env, fallback, low, high):
    """A limit from the environment (settings rows lib.iron-law-guard.*, see
    catalog/lanes.d/_lib.iron-law-guard.json). Out of range = the fallback."""
    raw = os.environ.get(env, "")
    n = int(raw) if re.fullmatch(r"[0-9]{1,6}", raw) else fallback
    return n if low <= n <= high else fallback


MAX_DEPTH = knob("IRON_LAW_PARSE_MAX_DEPTH", 25, 5, 50)
MAX_RECORDS = knob("IRON_LAW_PARSE_MAX_RECORDS", 20000, 1000, 50000)
MAX_BRACE = knob("IRON_LAW_PARSE_MAX_BRACE", 256, 16, 4096)

BARE = re.compile(r"[^ \t\n;&|()<>\\'\"`$]+")
DQ_RUN = re.compile(r'[^"\\$`]+')
NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
HOLDS = re.compile(r"(\$([A-Za-z_]\w*|\{[A-Za-z_]\w*\}))+$")      # only expansions of names
ASSIGN = re.compile(r"[A-Za-z_][A-Za-z0-9_]*(\[[^\]]*\])?\+?=")
OPEN_SUBSCRIPT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*\[[^\]]*$")
FD = re.compile(r"(\d+|\{[A-Za-z_]\w*\})(?=[<>])")
REDIR = re.compile(r"&>>|&>|<<<|<<-|<<|<>|<&|<|>>|>\||>&|>")
GLOB = re.compile(r"[*?]|\[.*\]", re.S)

CLOSES = {"}": "{", "fi": "if", "done": "loop"}
OPENS = {"{": "{", "if": "if", "while": "loop", "until": "loop"}
PEEL = {"then", "else", "elif", "do", "!"}

SHELLS = {"bash", "sh", "dash", "zsh", "ksh", "rbash"}
INTERP = re.compile(r"(python[\d.]*|pypy[\d.]*|node|nodejs|perl[\d.]*|ruby[\d.]*|php[\d.]*|deno|tsx|ts-node|[gmn]?awk)$")
EVAL = re.compile(r"(-[ep]|--eval|--print)(=|$)")          # bun -e, but not bun run
# Commands that read stdin as data and never run it.
SINKS = set(
    "cat tee grep egrep fgrep rg sed awk gawk mawk nawk jq git gh curl diff patch base64 wc sort"
    " head tail cut tr uniq tac nl fold column paste comm join cmp md5sum sha1sum sha256sum cksum"
    " xxd od read mapfile readarray echo printf true false : test [ dd".split()
)
PKG = {"@prisma/cli": "prisma", "@vercel/cli": "vercel", "vercel-cli": "vercel"}

# wrapper -> (short flags, short options with a value, short options with an
# optional glued value, long flags, long options with a value, positionals
# before the command). An option that is not listed leaves the option as the
# command word: the guard then scans the rest of the record for a guarded verb.
WRAPPERS = {
    "sudo": ("AbBEeHiKklnPSsvV", "CDghpRrtTuU", "",
             "askpass background bell preserve-env edit set-home login remove-timestamp reset-timestamp list"
             " non-interactive preserve-groups stdin shell validate version",
             "close-from chdir group host prompt chroot role type command-timeout other-user user", 0),
    "doas": ("Lns", "Cu", "", "", "", 0),
    "env": ("i0v", "uCS", "", "ignore-environment null debug list-signal-handling block-signal default-signal"
            " ignore-signal", "unset chdir split-string", 0),
    "nice": ("0123456789", "n", "", "", "adjustment", 0),
    "ionice": ("t", "cnpPu", "", "ignore", "class classdata pid pgid uid", 0),
    "nohup": ("", "", "", "", "", 0),
    "busybox": ("", "", "", "", "", 0),
    "strace": ("cCdDfFhiknqrTtvVwxyYzZ", "abeEIoOpPsSuUX", "", "", "", 0),
    "timeout": ("vfp", "ks", "", "foreground preserve-status verbose", "kill-after signal", 1),
    "stdbuf": ("", "ioe", "", "", "input output error", 0),
    "setsid": ("cfw", "", "", "ctty fork wait", "", 0),
    "command": ("p", "", "", "", "", 0),
    "builtin": ("", "", "", "", "", 0),
    "exec": ("cl", "a", "", "", "", 0),
    "time": ("apqvV", "fo", "", "append portability quiet verbose", "format output", 0),
    "xargs": ("0oprtx", "adEILnPs", "eil",
              "null open-tty interactive no-run-if-empty verbose exit show-limits replace eof max-lines",
              "arg-file delimiter max-args max-procs max-chars process-slot-var", 0),
    "flock": ("enosuxFv", "wE", "", "exclusive nb nonblock no-fork close shared unlock verbose",
              "timeout wait conflict-exit-code", 1),
    "chroot": ("", "", "", "skip-chdir", "userspec groups", 1),
    "watch": ("bcegtwx", "nq", "d", "beep color errexit chgexit no-title no-wrap exec differences precise",
              "interval equexit", 0),
    "rtk": ("vqu", "", "", "verbose quiet ultra-compact skip-env", "", 0),
    "npx": ("yqs", "pcw", "", "yes no no-install quiet silent ignore-existing offline prefer-offline"
            " prefer-online workspaces include-workspace-root", "package call workspace cache userconfig registry"
            " prefix loglevel", 0),
}
WRAPPERS["bunx"] = WRAPPERS["npx"]
WRAPPERS["dotenv"] = ("o", "efvpc", "", "override debug no-expand quiet", "env file variable", 0)
WRAPPERS["corepack"] = ("", "", "", "", "", 0)
SSH = ("46AaCfGgKkMNnqsTtVvXxYy", "BbcDEeFIiJLlmOopQRSWw", "", "", "", 0)
UV = ("qvn", "pPCif", "", "quiet verbose no-project isolated active no-sync locked frozen offline all-extras"
      " all-groups dev no-dev no-cache no-env-file", "with with-editable with-requirements extra group python env-file"
      " project directory package index index-url default-index extra-index-url", 0)
# Commands that run a command somewhere else: a box, a container, a terminal. Each
# argument that holds a space is read as a shell text, and the words after `--` as
# a command. Any other command that is no reader of data (SINKS) and that the
# parser does not know is judged by the two rules of Context.carried.
CARRIERS = set(
    "docker podman nerdctl docker-compose kubectl oc fly flyctl heroku railway doppler op infisical tmux screen"
    " script ltrace unshare nsenter parallel entr nodemon concurrently hyperfine vagrant multipass lxc at batch".split()
)
GLUED = re.compile(r"--?[A-Za-z][\w-]*=")
SPLITS = re.compile(r"[;&|\n]")
STDIN_FILE = re.compile(r"/dev/stdin$|/dev/fd/0$|/proc/self/fd/0$")
RUNNERS = {"npm": ("exec", "x"), "pnpm": ("exec", "dlx"), "yarn": ("exec", "dlx"), "bun": ("x",), "uv": ("run",)}
RUNNER_VALUES = {"-C", "--dir", "--prefix", "--filter", "-F", "-w", "--workspace", "--cwd"}


# A positional parameter in a word: $@ $* $1 ${1} ${@:2} ${1:-x}.
POSITIONAL = re.compile(r"\$(?:([@*])|(\d)|\{([@*]|\d+)([^{}]*)\})")


class Unparsed(Exception):
    pass


class Word(object):
    """val + mask. One mask character per value character: u unquoted, q quoted,
    e the value of a resolved unquoted $NAME, v / V an unresolved expansion
    inside / outside double quotes."""
    __slots__ = ("val", "mask", "asg")

    def __init__(self, val, mask, asg=0):
        self.val, self.mask, self.asg = val, mask, asg

    def plain(self):
        return not self.mask.strip("u")

    def flags_from(self, k=0):
        val, mask = self.val[k:], self.mask[k:]
        if not mask.strip("q"):
            return ""
        live = "".join(c if m in "ue" else "\0" for c, m in zip(val, mask))
        out = "g" if GLOB.search(live) else ""
        if "{" in live and "}" in live and ".." in live:
            out += "b"
        if "v" in mask or "V" in mask:
            out += "v"
        return out


class Heredoc(object):
    __slots__ = ("delim", "quoted", "tabs", "body", "ended")

    def __init__(self, delim="", quoted=True, tabs=False, body=""):
        self.delim, self.quoted, self.tabs, self.body, self.ended = delim, quoted, tabs, body, True


class Cmd(object):
    __slots__ = ("kind", "words", "redirs", "docs", "ups", "outer", "outs", "peeled")

    def __init__(self, ups=(), kind="cmd", words=None):
        self.kind, self.ups = kind, ups
        self.words = words or []
        self.redirs = []      # (op, Word), op with its fd in front
        self.docs = []        # own heredocs and here-strings
        self.outer = []       # heredocs of an enclosing compound command
        self.outs = []        # output redirects of an enclosing compound command
        self.peeled = None


ANSI = {"n": "\n", "t": "\t", "r": "\r", "a": "\a", "b": "\b", "f": "\f", "v": "\v", "e": "\x1b", "E": "\x1b",
        "\\": "\\", "'": "'", '"': '"', "?": "?"}
ANSI_RE = re.compile(r"\\(?:x([0-9a-fA-F]{1,2})|u([0-9a-fA-F]{1,4})|U([0-9a-fA-F]{1,8})|0?([0-7]{1,3})|c(.)|(.))", re.S)


def unescape(text):
    # \xHH and \NNN are bytes, not letters: `printf %q` in the C locale writes one
    # UTF-8 letter as two or more of them. The last line joins them again.
    def byte(n):
        return chr(n) if n < 128 else chr(0xDC00 + n)

    def one(m):
        h = m.group(1) or m.group(2) or m.group(3)
        if h:
            n = int(h, 16)
            if m.group(1):
                return byte(n)
            return chr(n) if n < 0x110000 and not 0xD800 <= n < 0xE000 else ""
        if m.group(4):
            return byte(int(m.group(4), 8) & 255)
        if m.group(5):
            return chr(ord(m.group(5)) & 31)
        return ANSI.get(m.group(6), "\\" + m.group(6))
    return ANSI_RE.sub(one, text).encode("utf-8", "surrogateescape").decode("utf-8", "surrogateescape")


def braces(val, mask):
    """[(val, mask)] after comma-brace expansion. More than MAX_BRACE: Unparsed."""
    todo, done = [(val, mask)], []
    while todo:
        v, m = todo.pop()
        split = _brace(v, m)
        if split is None:
            done.append((v, m))
        else:
            todo.extend(reversed(split))
        if len(todo) + len(done) > MAX_BRACE:
            raise Unparsed("brace expansion too large")
    return done


def _brace(v, m):
    i = v.find("{")
    while i >= 0:
        if m[i] == "u":
            depth, cuts = 0, [i]
            for j in range(i, len(v)):
                if m[j] != "u":
                    continue
                if v[j] == "{":
                    depth += 1
                elif v[j] == "}":
                    depth -= 1
                    if depth == 0:
                        if len(cuts) > 1:
                            cuts.append(j)
                            return [(v[:i] + v[a + 1:b] + v[j + 1:], m[:i] + m[a + 1:b] + m[j + 1:])
                                    for a, b in zip(cuts, cuts[1:])]
                        break
                elif v[j] == "," and depth == 1:
                    cuts.append(j)
        i = v.find("{", i + 1)
    return None


class Parser(object):
    """Text -> self.out, a flat list of Cmd in execution order."""

    def __init__(self, text, ctx, out=None):
        self.s, self.n, self.i = text, len(text), 0
        self.ctx = ctx
        self.out = [] if out is None else out
        self.pending = []

    def parse(self):
        self.block(None, ())
        self.bodies()
        return self.out

    # --- lists and compound commands ---------------------------------------
    def blanks(self, newlines=False):
        s, n = self.s, self.n
        while self.i < n:
            c = s[self.i]
            if c in " \t":
                self.i += 1
            elif c == "\\" and s.startswith("\\\n", self.i):
                self.i += 2
            elif newlines and c == "\n":
                self.i += 1
                self.bodies()
            elif newlines and c == "#":
                self.comment()
            else:
                break

    def comment(self):
        j = self.s.find("\n", self.i)
        self.i = self.n if j < 0 else j

    def bodies(self):
        """Read the bodies of the heredocs opened on the line that just ended."""
        s, n = self.s, self.n
        todo, self.pending = self.pending, []
        for d in todo:
            lines, d.ended = [], False
            while self.i < n:
                j = s.find("\n", self.i)
                j = n if j < 0 else j
                line = s[self.i:j]
                self.i = min(j + 1, n)
                if d.tabs:
                    line = line.lstrip("\t")
                if line == d.delim:
                    d.ended = True
                    break
                lines.append(line)
            d.body = "\n".join(lines)
            if not d.quoted:
                Parser(d.body, self.ctx, self.out).quoted_run([], [], None)

    def block(self, closer, ups):
        """Commands up to `closer`: None = end of text, ")" , "}" or "case"
        (returns True at `esac`, False at `;;`)."""
        out, s, n = self.out, self.s, self.n
        stack = []
        base = elem = ups                # stdin sources: of the list, of this pipeline element
        start = len(out)                 # where this pipeline element begins in out
        cmd, comp = Cmd(elem), None      # comp: out index where a just-closed compound began
        named = []                       # functions whose body is open: (name, out index, stack depth)
        self.ctx.deeper()

        def finish():
            nonlocal cmd, comp
            if comp is not None:
                for c in out[comp:]:
                    c.outer.extend(cmd.docs)
                    c.outs.extend(cmd.redirs)
            elif cmd.words or cmd.redirs or cmd.docs:
                out.append(cmd)
                self.ctx.assign(cmd.words)
            comp = None
            # A line break can stand between `name()` and its body.
            while named and named[-1][2] == len(stack) and len(out) > named[-1][1]:
                name, at, _ = named.pop()
                self.ctx.funcs.setdefault(name, []).append(out[at:])

        def cut(pipe=False):
            nonlocal cmd, elem, start
            finish()
            elem = out[start:] if pipe else base
            start = len(out)
            cmd = Cmd(elem)

        while True:
            self.blanks()
            if self.i >= n:
                if closer or stack:
                    raise Unparsed("unexpected end of text")
                cut()
                break
            c = s[self.i]
            if c == "\n":
                cut()
                self.i += 1
                self.bodies()
                continue
            if c == "#":
                self.comment()
                continue
            if c == ";":
                cut()
                m = 1
                if s.startswith((";;", ";&"), self.i):
                    if closer != "case" or stack:
                        raise Unparsed("stray ;;")
                    self.i += 3 if s.startswith(";;&", self.i) else 2
                    self.ctx.depth -= 1
                    return False
                self.i += m
                continue
            if c == "&" and not s.startswith("&>", self.i):
                self.i += 2 if s.startswith("&&", self.i) else 1
                cut()
                continue
            if c == "|":
                pipe = not s.startswith("||", self.i)
                self.i += 2 if s.startswith(("||", "|&"), self.i) else 1
                cut(pipe)
                continue
            if c == ")":
                if closer != ")" or stack:
                    raise Unparsed("stray )")
                cut()
                self.i += 1
                break
            if c == "(":
                if cmd.words:
                    j = self.i + 1
                    while j < n and s[j] in " \t":
                        j += 1
                    if len(cmd.words) == 1 and j < n and s[j] == ")":   # name() { ...
                        self.i = j + 1
                        named.append((cmd.words[0].val, len(out), len(stack)))
                        cmd = Cmd(elem)
                        continue
                    raise Unparsed("stray (")
                if comp is not None:
                    raise Unparsed("stray (")
                at = len(out)
                if not (s.startswith("((", self.i) and self.arith(2)):
                    self.i += 1
                    out.append(Cmd(kind="enter"))
                    self.block(")", elem)
                    out.append(Cmd(kind="leave"))
                comp = at
                continue
            if c in "<>&" and not s.startswith(("<(", ">("), self.i) or FD.match(s, self.i):
                self.redirect(cmd)
                continue

            first = not cmd.words and not cmd.redirs
            words = self.word(cmdpos=not cmd.words)
            w = words[0] if len(words) == 1 else None
            kw = w.val if first and w is not None and w.plain() else ""
            if kw in CLOSES or kw == "esac" or kw in PEEL or kw in OPENS:
                if comp is not None:
                    cut()
                if kw == "}" and closer == "}" and not stack:
                    break
                if kw == "esac":
                    if closer != "case" or stack:
                        raise Unparsed("stray esac")
                    self.ctx.depth -= 1
                    return True
                if kw in CLOSES:
                    if not stack or stack[-1][0] != CLOSES[kw]:
                        raise Unparsed("stray " + kw)
                    _, base, elem, start = stack.pop()
                    cmd, comp = Cmd(elem), start
                elif kw in OPENS:
                    stack.append((OPENS[kw], base, elem, start))
                    base, start = elem, len(out)
                continue
            if comp is not None:
                raise Unparsed("word after a compound command")
            if kw in ("for", "select"):
                stack.append(("loop", base, elem, start))
                base, start = elem, len(out)
                self.for_head()
                continue
            if kw == "case":
                at = len(out)
                self.case(elem)
                comp = at
                continue
            if kw == "function":
                self.blanks()
                named.append(("".join(x.val for x in self.word()), len(out), len(stack)))
                self.blanks()
                m = re.compile(r"\([ \t]*\)").match(s, self.i)
                if m:
                    self.i = m.end()
                continue
            if kw == "coproc":
                m = re.compile(r"[ \t]*[A-Za-z_]\w*[ \t]+(?=[{(])").match(s, self.i)
                if m:
                    self.i = m.end()
                continue
            if kw == "time":
                m = re.compile(r"[ \t]+(-p(?=[ \t\n])|(?!-))").match(s, self.i)
                if m:
                    self.i = m.end()
                    continue
            cmd.words.extend(words)
            if kw == "[[":
                self.cond(cmd)
        self.ctx.depth -= 1
        return True

    def for_head(self):
        self.blanks()
        if self.s.startswith("((", self.i):
            if not self.arith(2):
                raise Unparsed("for ((")
            return
        name = self.word()
        self.blanks(newlines=True)
        words = [Word("for", "uuu")] + name
        if re.compile(r"in(?=[ \t\n;])").match(self.s, self.i):
            self.i += 2
            words.append(Word("in", "uu"))
            while True:
                self.blanks()
                if self.i >= self.n or self.s[self.i] in "\n;&#":
                    break
                got = self.i
                words.extend(self.word())
                if self.i == got:
                    raise Unparsed("for list")
        self.out.append(Cmd(kind="for", words=words))

    def case(self, ups):
        self.blanks()
        self.word()
        self.blanks(newlines=True)
        if not self.s.startswith("in", self.i):
            raise Unparsed("case without in")
        self.i += 2
        while True:
            self.blanks(newlines=True)
            if self.i >= self.n:
                raise Unparsed("open case")
            if re.compile(r"esac(?![^ \t\n;&|()<>])").match(self.s, self.i):
                self.i += 4
                return
            if self.s[self.i] == "(":
                self.i += 1
            while True:                                 # pattern [| pattern]* )
                self.blanks(newlines=True)
                got = self.i
                self.word()
                self.blanks(newlines=True)
                if self.i < self.n and self.s[self.i] in "|)":
                    self.i += 1
                    if self.s[self.i - 1] == ")":
                        break
                elif self.i == got or self.i >= self.n:
                    raise Unparsed("case pattern")
            if self.block("case", ups):
                return

    def cond(self, cmd):
        while True:
            self.blanks(newlines=True)
            if self.i >= self.n:
                raise Unparsed("open [[")
            words = self.word(cond=True)
            cmd.words.extend(words)
            if len(words) == 1 and words[0].val == "]]" and words[0].plain():
                return

    def redirect(self, cmd):
        m = FD.match(self.s, self.i)
        fd = m.group(1) if m else ""
        self.i += len(fd)
        op = REDIR.match(self.s, self.i).group()
        self.i += len(op)
        self.blanks()
        if op in ("<<", "<<-"):
            d = self.delimiter(op == "<<-")
            cmd.docs.append(d)
            self.pending.append(d)
            return
        words = self.word(split=False)
        if not words:
            raise Unparsed("redirect without a target")
        if op == "<<<":
            quoted = "v" not in words[0].mask and "V" not in words[0].mask
            cmd.docs.append(Heredoc(quoted=quoted, body=self.ctx.literal(words[0].val)))
        else:
            cmd.redirs.append((fd + op, words[0]))

    def delimiter(self, tabs):
        s, n, text, quoted = self.s, self.n, "", False
        start = self.i
        while self.i < n and s[self.i] not in " \t\n;&|()<>":
            c = s[self.i]
            if c in "'\"":
                j = s.find(c, self.i + 1)
                if j < 0:
                    raise Unparsed("open quote")
                text += s[self.i + 1:j]
                self.i, quoted = j + 1, True
            elif c == "\\":
                text += s[self.i + 1:self.i + 2]
                self.i, quoted = self.i + 2, True
            else:
                text += c
                self.i += 1
        if self.i == start:
            raise Unparsed("heredoc without a delimiter")
        return Heredoc(text, quoted, tabs)

    # --- words --------------------------------------------------------------
    def word(self, cmdpos=False, cond=False, split=True):
        """The word at self.i as a list: a resolved $NAME or a brace can make
        more than one word, and an empty unquoted $NAME makes none."""
        s, n, ctx = self.s, self.n, self.ctx
        val, mask, done = [], [], []
        asg, some = 0, False

        def add(text, kind):
            val.append(text)
            mask.append(kind * len(text))

        def close():
            if val or some:
                done.append(Word("".join(val), "".join(mask), asg))
            del val[:], mask[:]

        while self.i < n:
            c = s[self.i]
            if c in " \t\n":
                if cmdpos and not asg and c != "\n" and OPEN_SUBSCRIPT.match("".join(val)):
                    add(c, "q")
                    self.i += 1
                    continue
                break
            if c in ";&|()<>":
                if cond and "".join(val) == "]]":
                    break
                if c in "<>" and s.startswith("(", self.i + 1):
                    raw = self.substitution(self.i, self.i + 2)
                    add(raw, "V")
                    continue
                if cond:
                    add(c, "q")
                    self.i += 1
                    continue
                if c == "(" and val:
                    head = "".join(val)
                    if asg and asg == len(head):
                        self.array(head, add)
                        continue
                    if head[-1] in "?*+@!" and mask[-1][-1] == "u" and not (cmdpos and head == "!"):
                        a = self.i
                        self.extglob()
                        add("*", "u")                   # a pattern: flag g
                        add(s[a:self.i], "q")
                        continue
                break
            if c == "\\":
                if s.startswith("\\\n", self.i):
                    self.i += 2
                    continue
                add(s[self.i + 1:self.i + 2] or "\\", "q")
                self.i += 2
                some = True
            elif c == "'":
                j = s.find("'", self.i + 1)
                if j < 0:
                    raise Unparsed("open quote")
                add(s[self.i + 1:j], "q")
                self.i, some = j + 1, True
            elif c == '"':
                self.i += 1
                some = True
                got = self.quoted_run(val, mask, '"')
                if got is not None:                     # "${ARR[@]}"
                    done.extend(got)
                    some = False
            elif c == "`":
                add(self.backtick(False), "V")
            elif c == "$":
                text, kind, value = self.dollar(False)
                if kind == "array":
                    done.extend(value)
                elif kind == "var" and split and not asg:
                    for k, part in enumerate(re.split(r"[ \t\n]+", value)):
                        if k:
                            close()
                            some = False
                        add(part, "e")
                elif kind == "var":
                    add(value, "q")
                elif kind == "text":
                    add(value, "q")
                    some = True
                else:
                    add(text, "V")
            else:
                m = BARE.match(s, self.i)
                add(m.group(), "u")
                self.i = m.end()
                if not asg and "=" in m.group():
                    a = ASSIGN.match("".join(val))
                    if a and not "".join(mask)[:a.end()].strip("uqvV") and mask[0][:1] == "u":
                        asg = a.end()
        val = [v for v in val if v]
        close()
        if cond or not split:
            return done
        out = []
        for w in done:
            if "{" in w.val and not w.asg:
                out.extend(Word(v, m) for v, m in braces(w.val, w.mask) if v or w.mask == "")
            else:
                out.append(w)
        return out

    def array(self, head, add):
        self.i += 1
        items, a = [], self.i
        while True:
            self.blanks(newlines=True)
            if self.i >= self.n:
                raise Unparsed("open array")
            if self.s[self.i] == ")":
                break
            got = self.i
            items.extend(self.word())
            if self.i == got:
                raise Unparsed("array")
        add("(" + self.s[a:self.i] + ")", "V")
        self.i += 1
        if head[-2:] != "+=":
            self.ctx.arrays[head[:-1]] = items

    def extglob(self):
        depth = 0
        while self.i < self.n:
            c = self.s[self.i]
            if c == "\\":
                self.i += 1
            elif c in "'\"":
                self.i = self.s.find(c, self.i + 1)
                if self.i < 0:
                    raise Unparsed("open quote")
            elif c == "(":
                depth += 1
            elif c == ")":
                depth -= 1
            self.i += 1
            if not depth:
                return
        raise Unparsed("open pattern")

    def quoted_run(self, val, mask, end):
        """Double-quoted text up to `end` (None = a heredoc body, to the end of
        the text). Returns a word list for a bare "${ARR[@]}", else None."""
        s, n = self.s, self.n
        whole = None
        begin = self.i
        while self.i < n:
            c = s[self.i]
            if c == '"' and end:
                self.i += 1
                return whole
            if c == "\\":
                nxt = s[self.i + 1:self.i + 2]
                if nxt == "\n":
                    pass
                elif nxt and nxt in '$`"\\':
                    val.append(nxt)
                    mask.append("q")
                else:
                    val.append(c + nxt)
                    mask.append("q" * (1 + len(nxt)))
                self.i += 2
            elif c == "`":
                raw = self.backtick(True)
                val.append(raw)
                mask.append("v" * len(raw))
            elif c == "$":
                at = self.i
                text, kind, value = self.dollar(True)
                if kind == "array":
                    if at == begin and s.startswith('"', self.i) and not val:
                        whole = value
                        continue
                    kind, value = "text", " ".join(w.val for w in value)
                if kind:
                    val.append(value)
                    mask.append("q" * len(value))
                else:
                    val.append(text)
                    mask.append("v" * len(text))
            else:
                m = DQ_RUN.match(s, self.i)
                run = m.group() if m else c
                val.append(run)
                mask.append("q" * len(run))
                self.i += len(run)
        if end:
            raise Unparsed("open quote")
        return None

    # --- expansions: each leaves self.i after the expansion -------------------
    def dollar(self, dq):
        """-> (source text, kind, value). kind: "" unresolved, "var" a resolved
        $NAME, "array" its words, "text" literal text."""
        s, at = self.s, self.i
        nxt = s[at + 1:at + 2]
        if nxt == "(":
            if s.startswith("((", at + 1):
                self.i = at + 1
                if self.arith(2):
                    return s[at:self.i], "", None
            return self.substitution(at, at + 2), "", None
        if nxt == "{":
            return self.param(dq)
        if nxt == "[":
            self.i = at + 1
            if not self.arith(1, "[", "]"):
                raise Unparsed("open $[")
            return s[at:self.i], "", None
        if nxt == "'" and not dq:
            j = at + 2
            while j < self.n and s[j] != "'":
                j += 2 if s[j] == "\\" else 1
            if j >= self.n:
                raise Unparsed("open quote")
            self.i = j + 1
            return "", "text", unescape(s[at + 2:j])
        if nxt == '"' and not dq:
            self.i = at + 1
            return "", "text", ""
        m = NAME.match(s, at + 1)
        if m:
            self.i = m.end()
            return self.variable(s[at:self.i], m.group())
        if nxt and nxt in "0123456789@*#?$!-":
            self.i = at + 2
            return s[at:self.i], "", None
        self.i = at + 1
        return "", "text", "$"

    def variable(self, raw, name):
        value = self.ctx.vars.get(name)
        return (raw, "", None) if value is None else (raw, "var", value)

    def param(self, dq):
        s, n, at = self.s, self.n, self.i
        if s[at + 2:at + 3] and s[at + 2] in " \t\n|":           # ${ cmd; }
            self.i = at + 3
            self.out.append(Cmd(kind="enter"))
            self.block("}", ())
            self.out.append(Cmd(kind="leave"))
            return s[at:self.i], "", None
        m = re.compile(r"\{([A-Za-z_]\w*)(\[[@*]\])?\}").match(s, at + 1)
        if m:
            self.i = m.end()
            if not m.group(2):
                return self.variable(m.group(), m.group(1)) if m.group(1) in self.ctx.vars \
                    else (s[at:self.i], "", None)
            items = self.ctx.array(m.group(1))
            return (s[at:self.i], "", None) if items is None else (s[at:self.i], "array", items)
        m = re.compile(r"\{[!#]?(\w+|[@*#?$!-])?(\[[^\]]*\])?(:?[-=+?])?").match(s, at + 1)
        plain_quote = dq and bool(m.group(3))    # "${x:-it's}": the quote is a character
        self.i = max(at + 2, m.end(1))
        while self.i < n:
            c = s[self.i]
            if c == "}":
                self.i += 1
                return s[at:self.i], "", None
            if c == "\\":
                self.i += 2
            elif c == "'" and not plain_quote:
                j = s.find("'", self.i + 1)
                if j < 0:
                    raise Unparsed("open quote")
                self.i = j + 1
            elif c == '"':
                self.i += 1
                self.quoted_run([], [], '"')
            elif c == "`":
                self.backtick(dq)
            elif c == "$":
                self.dollar(dq)
            elif c in "<>" and s.startswith("(", self.i + 1) and not dq:
                self.substitution(self.i, self.i + 2)
            else:
                self.i += 1
        raise Unparsed("open ${")

    def substitution(self, at, inner):
        """$( ), <( ) and >( ): parse the commands inside, return the source text."""
        self.i = inner
        mark = len(self.out)
        self.out.append(Cmd(kind="enter"))
        self.block(")", ())
        self.out.append(Cmd(kind="leave"))
        raw = self.s[at:self.i]
        self.ctx.subs[raw] = self.out[mark:]
        return raw

    def backtick(self, dq):
        s, at, j = self.s, self.i, self.i + 1
        while j < self.n and s[j] != "`":
            j += 2 if s[j] == "\\" else 1
        if j >= self.n:
            raise Unparsed("open `")
        text = re.sub(r'\\([\\$`"])' if dq else r"\\([\\$`])", r"\1", s[at + 1:j])
        self.i = j + 1
        mark = len(self.out)
        self.out.append(Cmd(kind="enter"))
        Parser(text, self.ctx, self.out).parse()
        self.out.append(Cmd(kind="leave"))
        raw = s[at:self.i]
        self.ctx.subs[raw] = self.out[mark:]
        return raw

    def arith(self, depth, op="(", cl=")"):
        """Step over (( )) or [ ] at self.i. False, with nothing consumed, when
        it does not close as arithmetic: bash then reads two subshells."""
        s, n, at, mark = self.s, self.n, self.i, len(self.out)
        self.i += depth
        want = depth
        try:
            while self.i < n:
                c = s[self.i]
                if c == "\\":
                    self.i += 2
                elif c == "$":
                    self.dollar(True)
                elif c == "`":
                    self.backtick(True)
                elif c == '"':
                    self.i += 1
                    self.quoted_run([], [], '"')
                elif c == op:
                    depth += 1
                    self.i += 1
                elif c == cl:
                    if depth == want:
                        if s.startswith(cl * want, self.i):
                            self.i += want
                            return True
                        break
                    depth -= 1
                    self.i += 1
                else:
                    self.i += 1
        except Unparsed:
            pass
        self.i = at
        del self.out[mark:]
        return False


# --- database clients ---------------------------------------------------------
# db_facts() says two things about a client call, and the guard decides:
#   "local" / "remote"  local = every host the call names is this machine, and it
#                       names at least one. A host nobody can read is remote.
#   "read" / "write"    read = each statement on the command line is one SELECT,
#                       SHOW, EXPLAIN without ANALYZE, read-only WITH, \d or \l.
#                       A file, stdin, a prompt or unread text is write.
# Limit: a SELECT that calls a user-defined function that writes is a read.
LOCAL_HOSTS = {"localhost", "127.0.0.1", "::1", "[::1]"}
WRITE_WORDS = re.compile(
    r"\b(insert|update|delete|merge|into|drop|alter|truncate|create|grant|revoke|copy)\b", re.I)
WRITE_CALLS = re.compile(
    r"\b(setval|nextval|pg_(terminate|cancel)_backend|dblink\w*|lo_\w+|lowrite|pg_(drop|create|file)_\w+"
    r"|pg_(reload_conf|promote|rotate_logfile|switch_wal)|cron\s*\.\s*\w+)\s*\(", re.I)
MONGO_READ = re.compile(
    r"\s*(?:(?:printjson|print|(?:E?JSON)\.stringify)\()?db(?:\.getCollection\((?:'[^'\\]*'|\"[^\"\\]*\")\)|\.\w+)*?"
    r"\.(?:find|findOne|countDocuments|count|estimatedDocumentCount|distinct|aggregate|getIndexes|stats"
    r"|getCollectionNames|getCollectionInfos)\(")
MONGO_WRITE = re.compile(
    r"insert|update|delete|remove|drop|replace|save|rename|create|bulkWrite|findAndModify|findOneAnd|\$out|\$merge"
    r"|eval|load|command|require|process|function|=>|\bdb\b|this|;.*\S|\\|`", re.I | re.S)

# client -> (short flags, short options with a value, long flags, long options
# with a value, the options that name a host, that hold a statement, that only
# print something). An option that is not listed makes the call unreadable.
PSQL = ("aAbeEHlnqsStVwWxXz01?", "cdfFhLopPRTUv",
        "echo-all no-align echo-errors echo-queries echo-hidden html list no-readline quiet single-step single-line"
        " tuples-only version no-password password expanded no-psqlrc field-separator-zero record-separator-zero"
        " single-transaction csv help",
        "command dbname file field-separator host log-file output port pset record-separator table-attr username"
        " variable set", ("h", "host"), ("c", "command"), ("V", "version", "?", "help", "l", "list"))
MYSQL = ("ABbCcEfGHiLNnoqrsTtUVvWwXp?I", "DePShu",
         "batch column-names compress comments force html no-auto-rehash quick raw silent skip-column-names table"
         " unbuffered verbose vertical version wait xml no-beep skip-ssl ssl password help no-defaults line-numbers"
         " skip-line-numbers column-type-info safe-updates",
         "database execute port socket host user protocol default-character-set ssl-mode ssl-ca ssl-cert ssl-key"
         " connect-timeout max-allowed-packet init-command delimiter defaults-file defaults-extra-file"
         " defaults-group-suffix login-path", ("h", "host"), ("e", "execute", "init-command"),
         ("V", "version", "?", "help"))
MONGO = ("h", "upf", "quiet norc nodb version help tls ssl verbose json retryWrites",
         "eval host port username password authenticationDatabase authenticationMechanism file tlsCAFile"
         " tlsCertificateKeyFile apiVersion", ("host",), ("eval",), ("version", "help", "h"))
DB_CLIENTS = {"psql": PSQL, "mysql": MYSQL, "mariadb": MYSQL, "mongosh": MONGO, "mongo": MONGO}


def is_local_host(host):
    host = host.lower()
    if host[:3] == "%2f":
        return True
    return host in LOCAL_HOSTS or host[:1] == "/"


def url_is_local(url):
    """True when every host in a connection URL is this machine. URL parsers do
    not agree on `?`, `#` or a second `@` in front of the host: not local."""
    m = re.match(r"[A-Za-z][\w+.-]*://", url)
    if not m or re.search(r"[\\\s]", url):
        return False
    authority, _, rest = url[m.end():].partition("/")
    user, at, hosts = authority.rpartition("@")
    if at and re.search(r"[?#@]", user):
        return False
    hosts, _, query = hosts.partition("?")
    query = query or rest.partition("?")[2]
    seen = []
    for host in hosts.split(","):
        host = re.sub(r":\d*$", "", host)
        if host:
            seen.append(host)
    for pair in query.split("&"):
        key, _, value = pair.partition("=")
        if "%" in key or key.lower() == "service":
            return False
        if key.lower() in ("host", "hostaddr"):
            seen.extend(value.split(","))
    return bool(seen) and all(is_local_host(h) for h in seen)


def conninfo_hosts(text):
    """The hosts of a `host=x dbname=y` string, or None when it cannot be read."""
    pair = re.compile(r"\s*(\w+)\s*=\s*(?:'([^'\\]*)'|([^\s'\\]*))(?=\s|$)")
    i, hosts = 0, []
    while text[i:].strip():
        m = pair.match(text, i)
        if not m or m.group(1) == "service":
            return None
        if m.group(1) in ("host", "hostaddr"):
            hosts.extend((m.group(2) or m.group(3) or "").split(","))
        i = m.end()
    return hosts


def sql_is_read(sql, mysql):
    """True when `sql` is one statement that provably only reads."""
    sql = sql.strip()
    if not mysql and re.match(r"\\(d[\w+]*|l\+?|list\+?)(\s[^\\`;|]*)?$", sql):
        return True
    if re.search(r"\\['\"`]", sql):                  # escaped or not: that depends on the server
        return False
    bare, calls, i = [], [], 0                        # calls: with quoted names readable
    token = re.compile(r"--[^\n]*|/\*|'(?:[^']|'')*'|\"(?:[^\"]|\"\")*\"|`[^`]*`|\$(\w*)\$|['\"`#]|[^-/'\"`$#]+|.", re.S)
    while i < len(sql):
        m = token.match(sql, i)
        t, i = m.group(), m.end()
        if t[:2] == "--" and not (mysql and t[2:3].strip()):
            t = name = " "
        elif t == "/*":
            j = sql.find("*/", i)
            if j < 0 or "/*" in sql[i:j] or sql[i:i + 1] in "!+" or sql.startswith("M!", i):
                return False                          # open, nested, or run by MySQL
            i, t, name = j + 2, " ", " "
        elif len(t) > 1 and t[0] == "'" or mysql and len(t) > 1 and t[0] == '"':
            t = name = " '' "
        elif len(t) > 1 and t[0] in "\"`":
            t, name = " x ", " " + re.sub(r"\W", "_", t[1:-1]) + " "
        elif m.group(1) is not None:                  # $tag$ ... $tag$
            j = sql.find(t, i)
            if mysql or j < 0 or re.search(r"[\w$]$", "".join(bare)):
                return False
            i, t, name = j + len(t), " '' ", " '' "
        elif t in "'\"`" or t[:2] == "--" or t == "#" and mysql:
            return False
        else:
            name = t
        bare.append(t)
        calls.append(name)
    text, calls = "".join(bare).strip(), "".join(calls)
    text = re.sub(r"(\\[gG])?[\s;]*$" if mysql else r"[\s;]*$", "", text)
    if ";" in text or "\\" in text or WRITE_WORDS.search(text) or WRITE_CALLS.search(calls):
        return False
    verb = re.match(r"[\s(]*(\w+)", text)
    verb = verb.group(1).lower() if verb else ""
    if verb == "explain":
        return not re.search(r"\banaly[sz]e\b", text, re.I)
    return verb in ("select", "show", "with") or mysql and verb in ("desc", "describe")


def getopts(words, spec):
    """-> ([(option, Word)], [positional Word], readable)."""
    flags, valued, long_flags, long_valued = spec[:4]
    long_flags, long_valued = long_flags.split(), long_valued.split()
    opts, pos, good, i = [], [], True, 0
    while i < len(words):
        w = words[i]
        t = w.val
        i += 1
        if t == "--":
            pos.extend(words[i:])
            break
        if t[:2] == "--":
            key, eq, _ = t[2:].partition("=")
            if spec is MYSQL:
                key = key.replace("_", "-")
            if key in long_valued and not eq:
                opts.append((key, words[i] if i < len(words) else Word("", "")))
                i += 1
            elif key in long_valued or key in long_flags:
                k = len(t.partition("=")[0]) + 1
                opts.append((key, Word(t[k:], w.mask[k:])))
            else:
                good = False
        elif t[:1] == "-" and len(t) > 1:
            for k in range(1, len(t)):
                if t[k] in valued:
                    if t[k + 1:]:
                        opts.append((t[k], Word(t[k + 1:], w.mask[k + 1:])))
                    else:
                        opts.append((t[k], words[i] if i < len(words) else Word("", "")))
                        i += 1
                    break
                if t[k] not in flags:
                    good = False
                    break
                opts.append((t[k], Word("", "")))
                if spec is MYSQL and t[k] == "p":     # -p<password>
                    break
        else:
            pos.append(w)
    return opts, pos, good


def unread(w):
    return "v" in w.mask or "V" in w.mask


def sql_text(w):
    """The value with each expansion that nobody can read as one `?`."""
    return re.sub("\0+", "?", "".join("\0" if m in "vV" else c for c, m in zip(w.val, w.mask)))


def db_facts(name, words, env, stdin_words, fed):
    """-> "<local|remote> <read|write>" for the client call in words[1:]."""
    spec = DB_CLIENTS.get(name, PSQL)
    psql, mysql, mongo = spec is PSQL, spec is MYSQL, spec is MONGO
    opts, pos, good = getopts(words[1:], spec)
    given = {k for k, _ in opts}
    pairs = dict(e.partition("=")[::2] for e in env)
    sql = [sql_text(w) for k, w in opts if k in spec[5]]

    # --- where it connects: every host it names has to be local
    names = [w for k, w in opts if k in spec[4]]
    dbs = pos + [w for k, w in opts if psql and k in ("d", "dbname")]
    local = good and not any(unread(w) for w in names + dbs)
    hosts = [re.sub(r":\d+$", "", h) if mongo else h for w in names for h in w.val.split(",")]
    for w in dbs:
        if "://" in w.val:
            hosts.append("localhost" if url_is_local(w.val) else "remote")
        elif psql and "=" in w.val:
            got = conninfo_hosts(w.val)
            hosts.extend(["remote"] if got is None else got)
        elif mongo and w is pos[0] and re.search(r"[:/.]", w.val):
            hosts.append(re.split(r"[:/]", w.val)[0])
    if psql:
        address = pairs.get("PGHOSTADDR", os.environ.get("PGHOSTADDR"))
        for value in (address, pairs.get("PGHOST")):
            hosts.extend(value.split(",") if value else [])
        local = local and not any(pairs.get(k, os.environ.get(k)) for k in ("PGSERVICE", "PGSERVICEFILE"))
    elif mysql:
        hosts.extend(pairs[k] for k in ("MYSQL_HOST",) if k in pairs)
        if not hosts and given & {"S", "socket"}:     # a socket is this machine
            hosts.append("localhost")
    local = local and bool(hosts) and all(is_local_host(h) for h in hosts)
    if any(re.search(r"\\c(onnect)?\b|\bMongo\b|\bconnect\s*\(", t) for t in sql + stdin_words):
        local = False                                 # it goes on to another server

    # --- what it runs
    if not good or fed or not mysql and given & {"f", "file"}:
        read = False
    elif psql and any(k in ("o", "output", "L", "log-file") and (unread(w) or w.val.lstrip()[:1] == "|")
                      for k, w in opts):
        read = False                                  # -o '|command'
    elif not sql:
        read = bool(given & set(spec[6]))
    elif mongo:
        read = len(pos) < 2 and not any(re.search(r"\.m?js$", w.val) for w in pos)
        for t in sql:
            m = MONGO_READ.match(t)
            read = read and bool(m) and not MONGO_WRITE.search(t[m.end():].rstrip("; \n"))
    else:
        read = all(sql_is_read(t, mysql) for t in sql) and not (mysql and not given & {"e", "execute"})
    return ("local" if local else "remote") + " " + ("read" if read else "write")


def prisma_facts(words, env):
    """local when each database URL that the call itself gives is this machine."""
    urls = [e.partition("=")[2] for e in env if e.partition("=")[0] in ("DATABASE_URL", "DIRECT_URL")]
    given = [w for k, w in enumerate(words) if k and words[k - 1].val == "--url" or w.val[:6] == "--url="]
    if not any(e.startswith("DATABASE_URL=") for e in env) and not given:
        return "remote"
    urls += [w.val[6:] if w.val[:6] == "--url=" else w.val for w in given]
    return "local" if all(re.match(r"file:(?!//[^/])", u) or url_is_local(u) for u in urls) else "remote"


class Context(object):
    """What outlives one Parser: literal variables, substitutions, records."""

    def __init__(self, text):
        self.text, self.vars, self.arrays, self.subs = text, {}, {}, {}
        self.counts, self.lost = None, set()
        self.values, self.opening = {}, []   # name -> each value it was given; the names being opened
        self.seen = set()                    # what the outermost of them has opened already
        self.depth, self.records = 0, []
        self.files, self.runs = {}, []
        self.funcs, self.active = {}, []     # name -> bodies; the calls being followed
        self.called = set()                  # inner calls already followed in this outer call

    def deeper(self):
        self.depth += 1
        if self.depth > MAX_DEPTH * 4:
            raise Unparsed("too deep")

    def once(self, name):
        """True when the text names NAME one time besides its expansions, which
        is then the assignment. `read X`, `for X in` or a second X= makes two."""
        if self.counts is None:
            self.counts = {}
            for lead, word in re.findall(r"(\$\{?)?(\w+)", self.text):
                if not lead:
                    self.counts[word] = self.counts.get(word, 0) + 1
        return self.counts.get(name, 0) == 1

    def assign(self, words):
        if not words:
            return
        self.remember(words)
        if not words[0].asg:
            if words[0].val not in ("export", "declare", "local", "typeset", "readonly"):
                return
            words = words[1:]
        elif not all(w.asg for w in words):
            return
        for w in words:
            m = NAME.match(w.val)
            if not w.asg or not m:
                continue
            name = m.group()
            if name in self.vars or name in self.lost or w.asg != len(name) + 1 or not self.once(name) \
                    or "v" in w.mask or "V" in w.mask:
                self.vars.pop(name, None)
                self.lost.add(name)
            else:
                self.vars[name] = w.val[w.asg:]

    def remember(self, words):
        """Keep the text of every scalar assignment, also one that `assign` calls
        lost: opened() judges it where the variable is run."""
        for w in words:
            m = NAME.match(w.val)
            if not w.asg or not m or w.asg - len(m.group()) not in (1, 2):
                continue
            old = self.values.setdefault(m.group(), [])
            new = w.val[w.asg:]
            if w.asg == len(m.group()) + 2 and old:            # X+=...
                new = old[-1] + new
            if new.strip() and new not in old:
                old.append(new)

    def held(self, w, after=()):
        """(name, text) for each value that an unreadable word `$X`, `${X}` or `$X$Y` can hold.
        Variables that hold each other multiply: inside one use, a text is opened once
        for each list of words after it."""
        if not HOLDS.match(w.val):
            return
        if not self.opening:
            self.seen = set()
        rest = tuple(x.val for x in after)
        for name in NAME.findall(w.val):
            if name not in self.opening:
                for text in list(self.values.get(name, ())):
                    if (text, rest) not in self.seen:
                        self.seen.add((text, rest))
                        yield name, text

    def opened(self, c, w, via):
        """A command word that is a variable with an unreadable part (`X="cd /a && b $N"`;
        eval "$X"): its text, and its last command with the words that follow it."""
        for name, text in self.held(w[0], w[1:]):
            self.opening.append(name)
            try:
                self.shell(text, via)
                if len(w) > 1:
                    try:
                        cmds = [x for x in Parser(text, self).parse() if x.kind == "cmd" and x.words]
                    except Unparsed:
                        cmds = []
                    if cmds:
                        new = Cmd(c.ups, words=cmds[-1].words + w[1:])
                        new.redirs, new.docs, new.outer, new.outs = c.redirs, c.docs, c.outer, c.outs
                        self.simple(new, via)
            finally:
                self.opening.pop()

    def array(self, name):
        return self.arrays.get(name) if self.once(name) else None

    # --- command texts --------------------------------------------------------
    def literal(self, text):
        """`text` with each $( ) whose output is literal replaced by that output."""
        for raw, cmds in list(self.subs.items()):
            if raw in text:
                got = [t for c in cmds for t in self.output(c)]
                if got:
                    text = text.replace(raw, "\n".join(got).rstrip("\n"))
        return text

    def output(self, c, depth=0):
        """The literal texts a command writes to stdout, or []."""
        if c.kind != "cmd" or depth > MAX_DEPTH:
            return []
        w = self.peel(c).words
        name = self.name(w[0])[0] if w else ""
        if name == "echo":
            args, esc = [x.val for x in w[1:]], False
            while args and re.match(r"-[neE]+$", args[0]):
                esc = esc or "e" in args.pop(0)
            text = " ".join(args)
            return [unescape(text) if esc else text]
        if name == "printf":
            return [self.printf([x.val for x in w[1:] if x.val != "--"])]
        return self.stdin(c, depth + 1)

    @staticmethod
    def printf(args):
        if not args:
            return ""
        fmt, args = unescape(args[0]), args[1:]
        out = []
        while True:
            before = len(args)
            out.append(re.sub(r"%(%|[-+ #0-9.*]*[a-zA-Z])",
                              lambda m: "%" if m.group(1) == "%" else (args.pop(0) if args else ""), fmt))
            if not args or len(args) == before:
                return "".join(out)

    def stdin(self, c, depth=0):
        """The literal texts a command can read on stdin."""
        docs = [d.body for d in c.docs + c.outer]
        return docs or [t for u in c.ups for t in self.output(u, depth)]

    @staticmethod
    def name(w):
        """(command name, flags) of a command word."""
        if w.val in PKG:
            return PKG[w.val], ""
        k = len(w.val)
        while True:                              # the last / that is not in an expansion
            k = w.val.rfind("/", 0, k)
            if k < 0 or w.mask[k] not in "vV":
                break
        base, flags = w.val[k + 1:], w.flags_from(k + 1)
        if flags:
            return base, flags
        m = re.match(r"((?:@[^/@]+/)?([^@/]+))@", w.val)
        if m:
            return PKG.get(m.group(1), PKG.get(m.group(2), m.group(2))), ""
        base = base[:1] + base[1:].split("@")[0]
        return PKG.get(base, base), ""

    # --- wrappers -------------------------------------------------------------
    def options(self, w, spec):
        """Step over the options of w[0]. -> (next index, {option: value}, ok)."""
        flags, valued, glued, long_flags, long_valued, _ = spec
        long_flags, long_valued = long_flags.split(), long_valued.split()
        i, got = 1, {}
        while i < len(w):
            t = w[i].val
            if t == "--":
                return i + 1, got, True
            if t == "-" and w[0].val.endswith("env"):
                i += 1
                continue
            if t[:1] != "-" or t == "-":
                break
            after = w[i + 1].val if i + 1 < len(w) else ""
            if t[:2] == "--":
                key, eq, value = t[2:].partition("=")
                if key in long_flags:
                    i += 1
                elif key in long_valued:
                    got[key] = value if eq else after
                    i += 1 if eq else 2
                else:
                    return i, got, False
                continue
            for k in range(1, len(t)):
                if t[k] in valued:
                    got[t[k]] = t[k + 1:] or after
                    i += 1 if t[k + 1:] else 2
                    break
                if t[k] in glued:
                    got[t[k]] = t[k + 1:]
                    i += 1
                    break
                if t[k] not in flags:
                    return i, got, False
            else:
                i += 1
        return i, got, True

    def peel(self, c):
        if c.peeled is None:
            c.peeled = Peeled(self, c)
        return c.peeled

    # --- records --------------------------------------------------------------
    def record(self, kind, name="", flags="", words=(), env=(), redirs=(), stdin="", via=(), text="", fed=False):
        if len(self.records) >= MAX_RECORDS:
            raise Unparsed("too many commands")
        self.records.append((kind, name, flags, [(w.val, w.flags_from()) for w in words], list(env),
                             [(op, w.val, w.flags_from()) for op, w in redirs], stdin, list(via), text, fed))

    def shell(self, text, via, scope=True, params=()):
        """Parse `text` as shell and record its commands. params: $0, $1, ..."""
        mark, depth = len(self.records), self.depth
        self.depth += 4
        try:
            if self.depth > MAX_DEPTH * 4:
                raise Unparsed("too deep")
            cmds = Parser(text, self).parse()
            if scope:
                self.record("enter")
            self.emit(cmds, via)
            if params:
                self.bound(cmds, list(params[1:]), via, params[0])
            if scope:
                self.record("leave")
        except Unparsed:
            del self.records[mark:]
            self.record("unparsed", via=via, text=text)
        self.depth = depth

    def emit(self, cmds, via):
        for c in cmds:
            if c.kind == "cmd":
                self.simple(c, via)
            else:
                self.record(c.kind, words=c.words)
        for c in cmds:                                       # set -- gh pr merge 5; "$@"
            if c.kind == "cmd" and len(c.words) > 1 and c.words[0].val == "set":
                w = c.words[1:]
                while w and w[0].val[:1] in ("-", "+") and w[0].val != "--":
                    w = w[1:]
                self.bound(cmds, w[1:] if w and w[0].val == "--" else w, via)

    # --- positional parameters --------------------------------------------------
    def bound(self, cmds, args, via, zero=None):
        """Judge again each command of `cmds` that reads $@, $* or $1.. (and $0,
        when `zero` is known), with `args` in their place. After a `shift` the
        first of them can be any: each is tried. MAX_RECORDS bounds the work."""
        if not args and zero is None:
            return
        shifted = any(c.words and c.words[0].val == "shift" for c in cmds)
        for k in range(len(args) + 1 if shifted else 1):
            for c in cmds:
                got = self.bind(c, args[k:], zero)
                if got is not None:
                    self.simple(got, via)

    def bind(self, c, args, zero):
        """A copy of `c` with its positional parameters filled in, or None when it
        reads none."""
        if c.kind != "cmd":
            return None
        hit = False

        def fill(w):
            nonlocal hit
            got = self.fill(w, args, zero)
            hit = hit or got is not None
            return [w] if got is None else got

        def text(m):
            got = self.pick(m, args, zero)
            return m.group() if got is None else " ".join(x.val for x in got)

        def doc(d):
            nonlocal hit
            body = d.body if d.quoted else POSITIONAL.sub(text, d.body)
            if body == d.body:
                return d
            hit = True
            new = Heredoc(d.delim, d.quoted, d.tabs, body)
            new.ended = d.ended
            return new

        def up(u):
            nonlocal hit
            got = self.bind(u, args, zero)
            hit = hit or got is not None
            return u if got is None else got

        new = Cmd([up(u) for u in c.ups], words=[x for w in c.words for x in fill(w)])
        new.redirs = [(op, x) for op, w in c.redirs for x in fill(w)[:1]]
        new.docs, new.outer, new.outs = [doc(d) for d in c.docs], [doc(d) for d in c.outer], c.outs
        return new if hit else None

    @staticmethod
    def pick(m, args, zero):
        """The words that one POSITIONAL match stands for, or None: not known."""
        which, op = m.group(1) or m.group(2) or m.group(3), m.group(4) or ""
        if which in "@*":
            cut = re.match(r":\s*(\d+)", op)
            return args[max(int(cut.group(1)) - 1, 0):] if cut else args
        if op.startswith((":+", "+")):
            return None
        n = int(which)
        if n == 0:
            return None if zero is None else [zero]
        return [args[n - 1]] if n <= len(args) else None

    def fill(self, w, args, zero):
        """The words that `w` gives with its positional parameters filled in, or
        None when it has none. A $( ) keeps its text: its commands are bound on
        their own."""
        ends = [k for k in (w.val.find(x) for x in ("$(", "`", "<(", ">(")) if k >= 0]
        end = min(ends) if ends else len(w.val)
        val, mask, at = "", "", 0
        for m in POSITIONAL.finditer(w.val, 0, end):
            got = self.pick(m, args, zero) if w.mask[m.start()] in "vV" else None
            if got is None:
                continue
            if m.span() == (0, len(w.val)) and w.mask[0] == "V":       # split into fields
                out = []
                for x in got:
                    if x.mask.strip("uqe") or not re.search(r"\s", x.val):
                        out.append(x)
                    else:
                        out.extend(Word(t, "q" * len(t)) for t in x.val.split())
                return out
            if m.span() == (0, len(w.val)) and "*" not in m.group():   # "$@", "$1"
                return [Word(x.val, x.mask) for x in got]
            val += w.val[at:m.start()] + " ".join(x.val for x in got)
            mask += w.mask[at:m.start()] + "q".join(x.mask for x in got)
            at = m.end()
        if not at:
            return None
        return [Word(val + w.val[at:], mask + w.mask[at:], w.asg)]

    def simple(self, c, via):
        p = self.peel(c)
        w, via = p.words, via + p.via
        name, flags = self.name(w[0]) if w else ("", "")
        fed = self.stdin(c)
        interp = not flags and (INTERP.match(name) or name == "bun" and any(EVAL.match(x.val) for x in w[1:3]))
        text = ""
        if name == "prisma" or name in RUNNERS and len(w) > 1 and w[1].val == "prisma":
            text = prisma_facts(w, p.env)
        elif name in DB_CLIENTS or flags:
            stdin = bool(c.docs) or any(op[-1:] == "<" and t.val != "/dev/null" for op, t in c.redirs)
            text = db_facts(name, w, p.env, fed, stdin)
        elif name == "gh":
            text = "\n".join(fed)
        if interp:
            text = "\n".join([x.val for x in w[1:]] + fed)
            for x in w[1:]:
                self.runs.append((x.val.rsplit("/", 1)[-1], name))
        self.record("interp" if interp else "cmd", name, flags, w, p.env, c.redirs, "\n".join(fed), via, text,
                    bool(c.docs))
        for t in p.texts:
            self.shell(self.literal(t), via + p.shell, scope=p.scope, params=p.params)
        if p.reads_stdin:
            for t in fed:
                self.shell(self.literal(t), via + p.shell, params=p.params)
            for op, target in c.redirs:
                if op in ("<", "0<", "<>", "0<>"):
                    self.script(target, via + p.shell)
            for u in c.ups:                                  # cat x.sh | bash
                if u.kind == "cmd":
                    self.runs.extend((x.val.rsplit("/", 1)[-1], "") for x in self.peel(u).words[1:])
        else:
            for d in c.docs:
                if d.body and w and (not d.ended or not (name in SINKS or interp)):
                    self.shell(d.body, via + [name])
        if w:
            self.runs.append((w[0].val.rsplit("/", 1)[-1], ""))
        if p.script is not None:
            self.script(p.script, via)
        elif w and not flags and not interp and not p.shell and name not in SINKS and name not in DB_CLIENTS:
            self.carried(name, w, via + [name])
        # What this command writes, for a later command in the text that runs it.
        targets = [t for op, t in c.redirs + c.outs if ">" in op]
        if name == "tee":
            targets += [x for x in w[1:] if x.val[:1] != "-"]
        elif name == "dd":
            targets += [Word(x.val[3:], x.mask[3:]) for x in w[1:] if x.val.startswith("of=")]
        if targets:
            for t in self.output(c):
                for x in targets:
                    self.files.setdefault(x.val.rsplit("/", 1)[-1], []).append(t)
        if name == "find" and not flags:
            self.find_exec(w, via)
        # A call of a function that this text defines: its body with these words.
        call = w[0].val if w and not flags else ""
        key = tuple(x.val for x in w)
        if not self.active:
            self.called = set()
        if call in self.funcs and call not in self.active and key not in self.called:
            self.called.add(key)
            self.active.append(call)
            try:
                for body in self.funcs[call]:
                    self.bound(body, w[1:], via + [call])
            finally:
                self.active.pop()
        if w and flags:
            self.opened(c, w, via + [w[0].val])
            # The rest is judged below with w[1] as its command word, so only here is
            # w[1] judged as a text: `$SSH "cd /app && ..."`.
            self.carried(w[0].val, w[:2], via + [w[0].val])
        # A command word nobody can read (`$X`, `"$SUDO"`, `b[a]sh`) can be empty, a
        # wrapper or a shell: the rest is judged as a command too, `-c` text included.
        if len(w) > 1 and flags:
            rest = Cmd(c.ups, words=w[1:])
            rest.docs, rest.outer = c.docs, c.outer
            self.simple(rest, via + [w[0].val])
            k = 1
            while k < len(w) - 1 and w[k].val[:1] == "-" and not re.match(r"-[A-Za-z]*c$", w[k].val):
                k += 1
            if k < len(w) - 1 and w[k].val[:1] == "-":
                try:
                    self.shell(self.literal(w[k + 1].val), via + [w[0].val])
                except Unparsed:
                    pass                    # not shell (python -c): the guard reads its words

    def carried(self, name, w, via):
        """What an unknown command can run: `docker exec app sh -c "..."`, `tmux new -d '...'`."""
        for k in range(1, len(w)):
            word, flags = self.name(w[k])
            if word in SHELLS and not flags and k + 1 < len(w) and w[k + 1].val[:1] == "-":
                self.simple(Cmd(words=w[k:]), via)
                return
            if name in CARRIERS and w[k].val == "--" and k + 1 < len(w):
                self.simple(Cmd(words=w[k + 1:]), via)
                return
            text = GLUED.sub("", w[k].val, count=1)
            if " " in text.strip() and (name in CARRIERS or SPLITS.search(text)):
                self.shell(self.literal(text), via)
            for held, value in self.held(w[k]):              # docker exec app "$CMD"
                if " " in value.strip() and (name in CARRIERS or SPLITS.search(value)):
                    self.opening.append(held)
                    try:
                        self.shell(self.literal(value), via)
                    finally:
                        self.opening.pop()

    def script(self, w, via):
        """A file that a shell runs: a `<( )` with literal output is its text."""
        if w.val in self.subs:
            for c in self.subs[w.val]:
                for t in self.output(c):
                    self.shell(t, via)
        else:
            self.runs.append((w.val.rsplit("/", 1)[-1], ""))

    def find_exec(self, w, via):
        i = 1
        while i < len(w):
            if w[i].val in ("-exec", "-execdir", "-ok", "-okdir"):
                j = i + 1
                while j < len(w) and w[j].val not in (";", "+"):
                    j += 1
                # {} is a path only find knows: an expansion nothing can resolve.
                words = [Word("$(find)", "vvvvvvv") if x.val == "{}" else x for x in w[i + 1:j]]
                if words:
                    self.simple(Cmd(words=words), via + ["find"])
                i = j
            i += 1

    def finish(self):
        """Judge each file that the text both writes and runs."""
        while True:
            hit = next(((b, how) for b, how in self.runs if b in self.files), None)
            if hit is None:
                return
            for t in self.files.pop(hit[0]):
                if hit[1]:
                    self.record("interp", hit[1], via=[hit[0]], text=t)
                else:
                    self.shell(t, [hit[0]])


class Peeled(object):
    """One command with its assignments, wrappers and shells taken off."""

    def __init__(self, ctx, c):
        self.env, self.via, self.shell = [], [], []
        self.texts, self.scope = [], True      # shell texts that this command runs
        self.reads_stdin, self.script = False, None
        self.params = ()                       # $0, $1, ... of a `-c` or `-s` shell
        w = list(c.words)
        while w and w[0].asg:
            self.env.append(w.pop(0).val)
        self.words = w
        while w and self.step(ctx, c, w):
            w = self.words

    def assignments(self, w):
        while w and ASSIGN.match(w[0].val):
            self.env.append(w[0].val)
            w = w[1:]
        return w

    def step(self, ctx, c, w):
        """Take one wrapper off self.words. False when the command is reached."""
        name, flags = ctx.name(w[0])
        if flags:
            return False
        if name in SHELLS:
            return self.open_shell(ctx, name, w)
        if name == "eval":
            args = w[2:] if len(w) > 1 and w[1].val == "--" else w[1:]
            self.texts.append(" ".join(x.val for x in args))
            self.shell, self.scope = [name], False
            return False
        if name == "trap":
            args = [x for x in w[1:] if x.val != "--"]
            if args and args[0].val[:1] != "-":
                self.texts.append(args[0].val)
                self.shell = [name]
            return False
        if name in ("source", ".") and len(w) > 1:
            if STDIN_FILE.match(w[1].val):
                self.reads_stdin, self.shell = True, [name]
                return False
            self.script = w[1]
            return False
        if name in ("su", "runuser"):
            for k, x in enumerate(w[:-1]):
                if x.val in ("-c", "--command", "--session-command"):
                    self.texts.append(w[k + 1].val)
                    self.shell = [name]
            return False
        if name == "ssh":                                   # the words after the host are a shell text there
            i, got, ok = ctx.options(w, SSH)
            if ok and len(w) > i + 1:
                self.texts.append(" ".join(x.val for x in w[i + 1:]))
                self.shell = [name]
            return False
        if name in RUNNERS:
            k = 1
            while k < len(w) and w[k].val[:1] == "-":
                k += 2 if w[k].val in RUNNER_VALUES else 1
            if k >= len(w) or w[k].val not in RUNNERS[name]:
                return False
            w = [w[0]] + w[k + 1:]
            spec = UV if name == "uv" else WRAPPERS["npx"]
        elif name in WRAPPERS:
            spec = WRAPPERS[name]
        else:
            return False
        if name == "command" and len(w) > 1 and re.match(r"-p?[vV]", w[1].val):
            return False                                    # `command -v gh` runs nothing
        i, got, ok = ctx.options(w, spec)
        if not ok:
            self.via.append(name)
            self.words = w[i:]
            return False
        text = None
        if name == "env" and ("S" in got or "split-string" in got):
            text = got.get("S", got.get("split-string"))
        elif spec is WRAPPERS["npx"] and ("c" in got or "call" in got):
            text = got.get("c", got.get("call"))
        elif name == "watch":
            text = " ".join(x.val for x in w[i:])
            i = len(w)
        rest = w[i:]
        rest = rest[spec[5]:]
        if name == "flock" and rest and rest[0].val in ("-c", "--command"):
            text, rest = (rest[1].val if len(rest) > 1 else ""), []
        if text is not None:
            if name == "env":
                text = " ".join([text] + [x.val for x in rest])
            self.texts.append(text)
            self.shell = [name]
            return False
        if name in ("env", "sudo", "doas", "rtk"):
            rest = self.assignments(rest)
        if name == "rtk" and rest and rest[0].val == "proxy":
            rest = rest[1:]
        if name == "xargs" and rest:
            extra = [t for u in c.ups for t in ctx.output(u)] + [d.body for d in c.docs + c.outer]
            items = " ".join(extra).split()
            mark = got.get("I") or ("{}" if "i" in got else "")
            if mark and items:
                rest = [Word(x.val.replace(mark, " ".join(items)), "q" * len(x.val.replace(mark, " ".join(items))))
                        if mark in x.val else x for x in rest]
            rest = rest + [Word(t, "q" * len(t)) for t in items] + self.find_roots(ctx, c)
        if not rest:
            return False                                    # a wrapper with no command
        self.via.append(name)
        self.words = rest
        return True

    def find_roots(self, ctx, c):
        """The start directories of each `find` in front of this pipe."""
        out, todo = [], list(c.ups)
        while todo:
            u = todo.pop()
            if u.kind != "cmd":
                continue
            todo.extend(u.ups)
            w = ctx.peel(u).words
            if w and ctx.name(w[0])[0] == "find":
                roots, i = [], 1
                while i < len(w) and re.match(r"-([HLP]|O.*|D)$", w[i].val):
                    i += 2 if w[i].val == "-D" else 1
                while i < len(w) and w[i].val[:1] != "-" and w[i].val not in ("(", "!", ","):
                    roots.append(w[i])
                    i += 1
                out.extend(roots or [Word(".", "q")])
        return out

    def open_shell(self, ctx, name, w):
        i, inline, stdin, noexec = 1, False, False, False
        while i < len(w):
            t = w[i].val
            if t in ("--", "-"):
                i += 1
                break
            if t[:2] == "--":
                noexec = noexec or t == "--noexec"
                i += 2 if t in ("--rcfile", "--init-file") else 1
            elif t[:1] in ("-", "+") and len(t) > 1:
                if t[0] == "-":
                    inline, stdin, noexec = inline or "c" in t, stdin or "s" in t, noexec or "n" in t
                i += 1 + t.count("o") + t.count("O")
            elif not w[i].mask.strip("V") and t and i + 1 < len(w) and w[i + 1].val[:1] == "-":
                i += 1                                      # bash $FLAGS -c "..."
            else:
                break
        self.shell = [name]
        if inline:
            if i < len(w):
                self.texts.append(w[i].val)
                self.params = w[i + 1:]
        elif stdin or i >= len(w) or STDIN_FILE.match(w[i].val):
            self.reads_stdin = not noexec
            self.params = [Word(name, "q" * len(name))] + w[i:] if i < len(w) else ()
        elif not noexec:
            self.script = w[i]
            self.via.append(name)
            self.words = w[i:]
        return False


def main(argv):
    data = sys.stdin.buffer.read().decode("utf-8", "surrogateescape").replace("\0", "")
    ctx = Context(data)
    sys.setrecursionlimit(4000)
    try:
        ctx.emit(Parser(data, ctx).parse(), [])
        ctx.finish()
    except (Unparsed, RecursionError) as e:
        sys.stderr.write("shell-words: cannot parse: %s\n" % (e or "too deep"))
        return 3
    out = []
    if "--nul" in argv:
        for kind, name, flags, words, env, redirs, stdin, via, text, fed in ctx.records:
            f = [kind, name, flags, str(len(words))]
            for pair in words:
                f.extend(pair)
            f.append(str(len(env)))
            f.extend(env)
            f.append(str(len(redirs)))
            for three in redirs:
                f.extend(three)
            f += ["1" if fed else "", text]
            out.extend(x.replace("\0", "") + "\0" for x in f)
    else:
        import json
        for kind, name, flags, words, env, redirs, stdin, via, text, fed in ctx.records:
            out.append(json.dumps({
                "kind": kind, "cmd": name, "cmd_flags": flags, "words": [x[0] for x in words],
                "flags": [x[1] for x in words], "env": env,
                "redirects": [{"op": o, "target": t, "flags": f} for o, t, f in redirs],
                "stdin": stdin, "via": via, "text": text}) + "\n")
    sys.stdout.buffer.write("".join(out).encode("utf-8", "surrogateescape"))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
