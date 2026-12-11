#!/usr/bin/env python3
"""bin/lib/orphans-callers.py — the caller report behind
`bin/test-impact.sh orphans --callers` (BH-10666).

The question: which script under bin/ does no PRODUCTION file reach? The plain
`orphans` verb asks the other question (which script does no SUITE name). A
script that only its own suite names is dead weight: nothing runs it.

Usage (bin/test-impact.sh is the entry point; call this directly only to debug):
  python3 -I bin/lib/orphans-callers.py --root <dir> [--expired] [--today YYYY-MM-DD]
  python3 -I bin/lib/orphans-callers.py --root <dir> --span-check --base <commit> [--today YYYY-MM-DD]
  python3 -I bin/lib/orphans-callers.py --root <dir> --print-max-days

THE RULE (one spelling for every mode):
  SUBJECTS   files under bin/ with extension .sh, .py or .mjs. In a git tree:
             tracked plus untracked-not-ignored (a builder checks before it
             commits). Elsewhere (the hub's synced tree, a `git archive` of the
             base): every such file on disk, node_modules pruned.
  PRODUCTION every file under bin/ catalog/ config/ fly/ prompts/ rules/
             .github/ worker/ mcp/ cron/. tests/ and docs/ never count. A
             subject's own file never counts for itself, and neither does a
             file with the same name in another directory (bin/run.sh and
             bin/lib/run.sh do not vouch for each other under R1). Every
             file is read whole (no size cap); a file with a NUL byte in its
             first 8 KiB is binary and is skipped.
  R1 NAMED   a production file holds the subject's file name as a whole token
             (comment lines count: the ticket says "names"). `foo.sh.bak`,
             `xfoo.sh` and `foo.shx` do not name `foo.sh`.
  R2 GLOB    a production path token with a glob or a variable (`$x`, `${x}`
             read as `*`) in its last component reaches a subject when that
             component fnmatches the subject's name and the token's directory
             part ends in the subject's parent directory name. For bin/ and
             bin/lib/ the component must also start with a literal prefix of
             3 or more characters before the first `*`.
  R3 DIR     a file in a subdirectory D of bin/ (not bin/, bin/lib/,
             bin/remediations/, bin/oneoff/) is reached when a production line
             outside D names D as a directory: D's name followed by `/*`, `/$`,
             a quote, a space, `)` or the end of the line.
  R4 AKEY    bin/remediations/<name>.sh is reached when one production file
             outside bin/remediations/, on a non-comment line, holds the akey
             token `<name>:`, or both tokens `<f1>:` and `<f2>:` for a split of
             <name> at a `-`. bin/beat.sh rem_try composes the handler name
             from the akey; it does not list the directory. R2 and R3 do not
             apply to handlers.
  R5 OPERATOR-TOOL  `# OPERATOR-TOOL: <text>` in the first 30 lines, text not
             blank: not reported. Blank text: `operator-tool-no-reason`.
  R6 ONEOFF  a subject under bin/oneoff/ is judged only by its
             `# EXPIRES: YYYY-MM-DD` line (first 30 lines): none =
             `oneoff-no-expires`; unparseable = `bad-expires`; before today =
             `expired:<date>`; today or later = not reported. An EXPIRES line
             outside bin/oneoff/ has no effect.

OUTPUT: `<path>\\t<reason>` rows, sorted. Reasons: no-caller,
operator-tool-no-reason, oneoff-no-expires, bad-expires, expired:<date>.
--expired prints the expired rows only.

--span-check: for each bin/oneoff/ file that differs from <base> (git diff
--name-only plus untracked), the EXPIRES date minus the commit date must be at
most ORPHANS_ONEOFF_MAX_DAYS days and not below 0 (an EXPIRES before the
commit date is as wrong as one too far out). The knob is the settings row of
catalog/lanes.d/hotspot-split-ticket.knobs.d/ORPHANS_ONEOFF_MAX_DAYS.json; the
fallback is 30. The commit date is `git log -1 --format=%cs -- <file>`; a file
that is untracked or has uncommitted changes uses --today. Prints
`<path>\\t<expires>\\t<commit-date>\\t<days>\\t<max>` per file outside 0..max.

--print-max-days prints the limit --span-check applies (the knob, else the
fallback), so a caller's text never carries a second copy of the default.

rc 0 = answered (any number of rows). rc 2 = the root has no bin/, a git read
failed, or the knob is not a whole number in 1..365. On rc 2 nothing goes to
stdout: an empty list is never invented.
"""
import argparse
import datetime
import fnmatch
import os
import re
import subprocess
import sys

SUBJECT_EXT = (".sh", ".py", ".mjs")
PROD_DIRS = ("bin", "catalog", "config", "fly", "prompts", "rules", ".github",
             "worker", "mcp", "cron")
NO_DIR_RULE = {"bin", "bin/lib", "bin/remediations", "bin/oneoff"}
HEAD_LINES = 30
# Rule grammar, not a tuned value (the fix text names it): a glob in bin/ or
# bin/lib/ counts as a caller (R2) only with a literal prefix this long.
FLAT_GLOB_MIN_PREFIX = 3
# Fallback of the knob ORPHANS_ONEOFF_MAX_DAYS
# (catalog/lanes.d/hotspot-split-ticket.knobs.d/ORPHANS_ONEOFF_MAX_DAYS.json).
MAX_DAYS_FALLBACK = 30

TOKEN_RE = re.compile(r"[A-Za-z0-9_.-]+")
PATHTOK_RE = re.compile(r"[A-Za-z0-9_./*${}@#?-]+")
VAR_RE = re.compile(r"\$\{[^}]*\}|\$[A-Za-z_][A-Za-z0-9_]*|\$[0-9@*#?!]")
HDR_OP_RE = re.compile(r"^\s*(?:#|//)\s*OPERATOR-TOOL:(.*)$")
HDR_EXP_RE = re.compile(r"^\s*(?:#|//)\s*EXPIRES:(.*)$")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")


class Fail(Exception):
    pass


def git(root, *args):
    try:
        out = subprocess.run(["git", "-C", root] + list(args), capture_output=True, text=True)
    except OSError as e:
        raise Fail("git could not run: %s" % e)
    if out.returncode != 0:
        raise Fail("git %s failed: %s" % (" ".join(args), out.stderr.strip()[:200]))
    return out.stdout


def is_git(root):
    try:
        out = subprocess.run(["git", "-C", root, "rev-parse", "--show-toplevel"],
                             capture_output=True, text=True)
    except OSError:
        return False
    return out.returncode == 0 and os.path.realpath(out.stdout.strip()) == os.path.realpath(root)


def list_files(root, dirs, use_git):
    """Repo-relative files under <dirs> that exist on disk."""
    if use_git:
        out = git(root, "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--", *dirs)
        names = [n for n in out.split("\0") if n]
    else:
        names = []
        for d in dirs:
            top = os.path.join(root, d)
            if not os.path.isdir(top):
                continue
            for cur, subdirs, files in os.walk(top):
                subdirs[:] = [s for s in subdirs if s not in ("node_modules", ".git")]
                rel = os.path.relpath(cur, root)
                names.extend(os.path.join(rel, f) for f in files)
    return sorted({n for n in names if os.path.isfile(os.path.join(root, n))})


def read_text(root, rel):
    p = os.path.join(root, rel)
    try:
        with open(p, "rb") as fh:
            data = fh.read()
    except OSError:
        return ""
    if b"\0" in data[:8192]:
        return ""
    return data.decode("utf-8", "replace")


def is_comment(line):
    s = line.lstrip()
    return s.startswith("#") or s.startswith("//")


def head_header(text, rx):
    for line in text.splitlines()[:HEAD_LINES]:
        m = rx.match(line)
        if m:
            return m.group(1).strip()
    return None


def parse_date(s):
    if not DATE_RE.match(s):
        return None
    try:
        return datetime.date.fromisoformat(s)
    except ValueError:
        return None


def under(path, d):
    return path == d or path.startswith(d + "/")


def akey_stem(subj):
    return os.path.splitext(os.path.basename(subj))[0]


def akey_names(subj):
    """The akey tokens that can reach a handler: its stem, and both halves of
    every split of the stem at a `-`."""
    name = akey_stem(subj)
    out = {name}
    parts = name.split("-")
    for i in range(1, len(parts)):
        out.add("-".join(parts[:i]))
        out.add("-".join(parts[i:]))
    return out


class Index:
    """One pass over the production files."""

    def __init__(self, root, prod, wanted, akey_wanted):
        self.tokens = {}       # name token -> up to 2 files that hold it
        self.globs = []        # (file, dir part, last component)
        self.texts = {}        # file -> text, for R3
        self.akeys = {}        # akey token (without ':') -> set of files (non-comment lines)
        akey_re = re.compile(r"(?:^|[^A-Za-z0-9_-])([A-Za-z0-9_-]+):")
        for rel in prod:
            text = read_text(root, rel)
            if not text:
                continue
            self.texts[rel] = text
            toks = {t.rstrip(".") for t in set(TOKEN_RE.findall(text))}
            own = os.path.basename(rel)
            for tok in wanted.intersection(toks):
                # R1 matches a file name. A file with that same name (itself or
                # a namesake in another dir, each naming itself in its header)
                # is not a caller: bin/run.sh and bin/lib/run.sh must not
                # vouch for each other.
                if tok == own:
                    continue
                have = self.tokens.setdefault(tok, [])
                if rel not in have and len(have) < 2:
                    have.append(rel)
            if "*" in text or "$" in text:
                flat = text.replace('"', "").replace("'", "")
                for tok in set(PATHTOK_RE.findall(flat)):
                    if "/" not in tok or ("*" not in tok and "$" not in tok):
                        continue
                    tok = VAR_RE.sub("*", tok)
                    if "/" not in tok:
                        continue
                    dpart, last = tok.rsplit("/", 1)
                    if "*" in last:
                        self.globs.append((rel, dpart, last))
            if (not rel.startswith("bin/remediations/")
                    and any(k + ":" in text for k in akey_wanted)):
                for line in text.splitlines():
                    if ":" in line and not is_comment(line):
                        for k in akey_wanted.intersection(akey_re.findall(line)):
                            self.akeys.setdefault(k, set()).add(rel)

    def named(self, subj):
        return any(f != subj for f in self.tokens.get(os.path.basename(subj), []))

    def globbed(self, subj):
        parent = os.path.dirname(subj)
        pname = os.path.basename(parent)
        base = os.path.basename(subj)
        flat_dir = parent in ("bin", "bin/lib")
        for rel, dpart, last in self.globs:
            if rel == subj:
                continue
            if not (dpart == pname or dpart.endswith("/" + pname)):
                continue
            if flat_dir and len(last.split("*", 1)[0]) < FLAT_GLOB_MIN_PREFIX:
                continue
            if fnmatch.fnmatchcase(base, last):
                return True
        return False

    def dir_loaded(self, subj, cache):
        d = os.path.dirname(subj)
        if d in NO_DIR_RULE or not d.startswith("bin/"):
            return False
        if d in cache:
            return cache[d]
        name = os.path.basename(d)
        rx = re.compile(r"(?:^|[^A-Za-z0-9_.-])" + re.escape(name) + r"(?:/\*|/\$|[\"' )]|$)", re.M)
        hit = False
        for rel, text in self.texts.items():
            if under(rel, d) or name not in text:
                continue
            if rx.search(text):
                hit = True
                break
        cache[d] = hit
        return hit

    def akey(self, subj):
        name = akey_stem(subj)
        if self.akeys.get(name):
            return True
        parts = name.split("-")
        for i in range(1, len(parts)):
            f1, f2 = "-".join(parts[:i]), "-".join(parts[i:])
            if self.akeys.get(f1, set()) & self.akeys.get(f2, set()):
                return True
        return False


def report(root, today):
    if not os.path.isdir(os.path.join(root, "bin")):
        raise Fail("%s has no bin/" % root)
    use_git = is_git(root)
    subjects = [s for s in list_files(root, ["bin"], use_git) if s.endswith(SUBJECT_EXT)]
    prod = list_files(root, list(PROD_DIRS), use_git)
    wanted = {os.path.basename(x) for x in subjects}
    akey_wanted = set()
    for x in subjects:
        if under(x, "bin/remediations"):
            akey_wanted.update(akey_names(x))
    idx = Index(root, prod, wanted, akey_wanted)
    rows = []
    dcache = {}
    for s in subjects:
        text = read_text(root, s)
        if under(s, "bin/oneoff"):
            exp = head_header(text, HDR_EXP_RE)
            if exp is None:
                rows.append((s, "oneoff-no-expires"))
                continue
            d = parse_date(exp)
            if d is None:
                rows.append((s, "bad-expires"))
            elif d < today:
                rows.append((s, "expired:%s" % d.isoformat()))
            continue
        op = head_header(text, HDR_OP_RE)
        if op is not None:
            if op:
                continue
            rows.append((s, "operator-tool-no-reason"))
            continue
        if idx.named(s):
            continue
        if under(s, "bin/remediations"):
            if idx.akey(s):
                continue
        elif idx.globbed(s) or idx.dir_loaded(s, dcache):
            continue
        rows.append((s, "no-caller"))
    return sorted(rows)


def max_days():
    v = os.environ.get("ORPHANS_ONEOFF_MAX_DAYS", "")
    if v == "":
        return MAX_DAYS_FALLBACK
    if not re.match(r"^[0-9]{1,3}$", v) or not 1 <= int(v) <= 365:
        raise Fail("ORPHANS_ONEOFF_MAX_DAYS='%s' is not a whole number in 1..365" % v[:40])
    return int(v)


def span_check(root, base, today):
    limit = max_days()
    changed = git(root, "diff", "--name-only", "-z", base, "--", "bin/oneoff").split("\0")
    untracked = git(root, "ls-files", "--others", "--exclude-standard", "-z", "--", "bin/oneoff").split("\0")
    dirty = set(git(root, "diff", "--name-only", "-z", "HEAD", "--", "bin/oneoff").split("\0"))
    dirty |= set(untracked)
    out = []
    for f in sorted({p for p in changed + untracked if p}):
        if not os.path.isfile(os.path.join(root, f)):
            continue
        exp = head_header(read_text(root, f), HDR_EXP_RE)
        d = parse_date(exp) if exp else None
        if d is None:
            continue  # no or bad EXPIRES is a report row, judged there
        if f in dirty:
            cdate = today
        else:
            cs = git(root, "log", "-1", "--format=%cs", "--", f).strip()
            cdate = parse_date(cs)
            if cdate is None:
                raise Fail("no commit date for %s" % f)
        days = (d - cdate).days
        # A date before the commit date is wrong too: the lane would delete
        # the script within a week of its merge.
        if days > limit or days < 0:
            out.append("%s\t%s\t%s\t%d\t%d" % (f, d.isoformat(), cdate.isoformat(), days, limit))
    return out


def main(argv):
    ap = argparse.ArgumentParser(prog="orphans-callers.py")
    ap.add_argument("--root", required=True)
    ap.add_argument("--expired", action="store_true")
    ap.add_argument("--today", default="")
    ap.add_argument("--span-check", action="store_true")
    ap.add_argument("--base", default="")
    ap.add_argument("--print-max-days", action="store_true")
    a = ap.parse_args(argv)
    try:
        if a.today:
            today = parse_date(a.today)
            if today is None:
                raise Fail("--today '%s' is not a YYYY-MM-DD date" % a.today[:40])
        else:
            today = datetime.datetime.now(datetime.timezone.utc).date()
        root = os.path.realpath(a.root)
        if a.print_max_days:
            lines = [str(max_days())]
        elif a.span_check:
            if not a.base:
                raise Fail("--span-check needs --base")
            lines = span_check(root, a.base, today)
        else:
            rows = report(root, today)
            if a.expired:
                rows = [r for r in rows if r[1].startswith("expired:")]
            lines = ["%s\t%s" % r for r in rows]
    except Fail as e:
        print("orphans-callers: %s" % e, file=sys.stderr)
        return 2
    sys.stdout.write("".join(l + "\n" for l in lines))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
