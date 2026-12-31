#!/usr/bin/env python3
"""bin/lib/archie-fm-union.py — BH-4585 (BH-4574.3): the append-only union
resolver behind Archie's rebase-repair playbook (bin/lib/archie-fm-repair.sh).

No network. No git writes: it reads the index stages of a path a merge left
conflicted (`git show :1:<p>`, `:2:<p>`, `:3:<p>`), and the only thing it
writes is the resolved file in the worktree, which the caller then stages.

  resolve  <worktree> <path>
      rc 0  the file is written; stdout is `shape=union-lines` or
            `shape=union-json`
      rc 1  refused; ONE reason line on stderr. Nothing is written.
      rc 2  could not run (no stages, git failed, a validator missing)

  diagnose <worktree> <path> [note]
      a bounded text block (<= 1500 chars) for a path left conflicted: the
      shape, each hunk's line range, the nearest enclosing definition above
      it, and up to 20 lines from each side. rc 0, or rc 2 when the stages
      cannot be read.

  untar    <tar> <dest> <declared-path>...
      extract a regenerate's output over <dest>, refusing the WHOLE archive
      (rc 1, nothing extracted) when any member is not a regular file or a
      directory, is absolute, has a `..` or `.git` (any case) component, is not
      under one of the declared paths, or would pass through or replace a
      symlink in <dest>, one that points inside <dest> included. Files are
      written under temp names and renamed after the last one is complete.

THE RULE (resolve). The three stages go through `git merge-file --diff3`, and
each conflict hunk is base B, ours O (the PR branch) and theirs T
(origin/<target>). With P the common prefix and S the common suffix of O and
T, O = P+Oa+S and T = P+Ta+S, and the candidate is P+Oa+Ta+S (Ta dropped when
it equals Oa).
  * lines files: accepted only when B == P+S in every hunk — both sides
    inserted at the same point and neither changed or deleted a base line —
    and the result passes the extension's validator (node --check for
    .js/.mjs/.cjs, an in-memory sqlite run under an authorizer that denies
    ATTACH/DETACH/PRAGMA and recursion for .sql, bash -n for .sh). A validator
    that rejects origin/<target>'s own copy cannot vouch for anything, so the
    path is refused, never "validated". The text is a PR's, so each validator
    has a deadline and a CPU limit, and the .sql one, which runs the text, does
    so in a child with a memory limit, no file writes and, under root, the user
    nobody (BH-12075). A validator that is stopped is a refusal.
  * JSON: the text is the two sides' own (never re-serialized, formatting and
    escapes stay byte for byte), a comma is repaired at the ours|theirs
    junction, and the candidate is accepted only when json.loads of it equals
    merge3(base, ours, theirs), an append-only structural merge: an unchanged
    side takes the other, dicts merge per key, a list needs base as a prefix
    of both sides and becomes base + ours' tail + theirs' tail minus
    duplicates. Anything else is refused.
"""
import itertools
import json
import os
import pwd
import re
import resource
import select
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
import tarfile
import tempfile
import time

MARK = 31
OPEN, BASE, MID, CLOSE = "<" * MARK, "|" * MARK, "=" * MARK, ">" * MARK
SIDE_MAX = 20
DIAG_MAX = 1500


class Refuse(Exception):
    pass


def enc(b):
    return b.decode("utf-8", "surrogateescape")


def stage(wt, n, path):
    r = subprocess.run(["git", "-C", wt, "show", ":%d:%s" % (n, path)],
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    return enc(r.stdout) if r.returncode == 0 else None


def stages(wt, path):
    return stage(wt, 1, path), stage(wt, 2, path), stage(wt, 3, path)


def merge3_text(base, ours, theirs):
    """[('ok', lines) | ('hunk', O, B, T)], from git merge-file --diff3."""
    with tempfile.TemporaryDirectory(prefix="afm-union-") as d:
        files = []
        for name, txt in (("ours", ours), ("base", base), ("theirs", theirs)):
            f = os.path.join(d, name)
            with open(f, "w", encoding="utf-8", errors="surrogateescape", newline="") as fh:
                fh.write(txt)
            files.append(f)
        r = subprocess.run(["git", "merge-file", "-p", "--diff3", "--marker-size=%d" % MARK,
                            "-L", "ours", "-L", "base", "-L", "theirs"] + files,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if r.returncode < 0 or r.returncode > 127:
        raise RuntimeError("git merge-file failed: %s" % enc(r.stderr).strip())
    out = enc(r.stdout).splitlines(keepends=True)
    segs, cur, i = [], [], 0
    while i < len(out):
        ln = out[i]
        if ln.startswith(OPEN + " ") or ln.rstrip("\r\n") == OPEN:
            if cur:
                segs.append(("ok", cur))
                cur = []
            o, b, t, part = [], [], [], "o"
            i += 1
            while i < len(out):
                s = out[i]
                if s.startswith(BASE):
                    part = "b"
                elif s.startswith(MID) and s.rstrip("\r\n") == MID:
                    part = "t"
                elif s.startswith(CLOSE):
                    break
                else:
                    {"o": o, "b": b, "t": t}[part].append(s)
                i += 1
            else:
                raise RuntimeError("unterminated conflict hunk in git merge-file output")
            segs.append(("hunk", o, b, t))
        else:
            cur.append(ln)
        i += 1
    if cur:
        segs.append(("ok", cur))
    return segs


def split(o, t):
    """(P, Oa, Ta, S) with O = P+Oa+S and T = P+Ta+S."""
    p = 0
    while p < len(o) and p < len(t) and o[p] == t[p]:
        p += 1
    s = 0
    while s < len(o) - p and s < len(t) - p and o[len(o) - 1 - s] == t[len(t) - 1 - s]:
        s += 1
    return o[:p], o[p:len(o) - s], t[p:len(t) - s], o[len(o) - s:]


def norm_eol(lines):
    """A side that ends without a newline gets one before the other is glued on."""
    if lines and not lines[-1].endswith("\n"):
        return lines[:-1] + [lines[-1] + "\n"]
    return lines


# ── validators ──────────────────────────────────────────────────────────────
def bounds():
    """(seconds, MB) for one validator run. The caller passes the settings rows
    archie.fm.validator_s and archie.fm.validator_mb; the fallbacks are here."""
    out = []
    for name, default, low, high in (("AFM_VALIDATOR_S", 10, 1, 300), ("AFM_VALIDATOR_MB", 512, 128, 4096)):
        v = os.environ.get(name, "")
        out.append(int(v) if re.fullmatch(r"[0-9]{1,9}", v) and low <= int(v) <= high else default)
    return tuple(out)


def _cpu_limit(seconds):
    # Above the deadline: the deadline is what names the reason.
    resource.setrlimit(resource.RLIMIT_CPU, (seconds + 1, seconds + 2))


def _drop_root():
    if os.geteuid() != 0:
        return
    who = pwd.getpwnam("nobody")
    os.setgroups([])
    os.setresgid(who.pw_gid, who.pw_gid, who.pw_gid)
    os.setresuid(who.pw_uid, who.pw_uid, who.pw_uid)
    if os.getresuid() != (who.pw_uid,) * 3 or who.pw_uid == 0:
        raise OSError("still root")


def _bounded_child(fd, fn, seconds, mb):
    """The child: one line on <fd>. `ok`, `no <reason>` or `norun <reason>`."""
    line = "norun the child did not start"
    try:
        _cpu_limit(seconds)
        resource.setrlimit(resource.RLIMIT_FSIZE, (0, 0))
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
        try:
            _drop_root()
        except (KeyError, OSError) as e:
            line = "norun cannot switch to nobody: %s" % e
        else:
            resource.setrlimit(resource.RLIMIT_AS, (mb << 20, mb << 20))
            why = fn()
            line = "ok" if why is None else "no %s" % why
    except MemoryError:
        line = "no it needs more than %d MB of memory" % mb
    except BaseException as e:
        line = "no %s: %s" % (type(e).__name__, e)
    finally:
        os.write(fd, " ".join(line[:400].split()).encode("utf-8", "replace"))
        os._exit(0)


def _bounded(fn, name):
    """fn() in a bounded child that is not root: None when it returned None, else
    a reason. Only the child's own `ok` and exit 0 is a pass."""
    seconds, mb = bounds()
    rfd, wfd = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(rfd)
        _bounded_child(wfd, fn, seconds, mb)
    os.close(wfd)
    got, late, end = b"", False, time.monotonic() + seconds
    try:
        while True:
            left = end - time.monotonic()
            if left <= 0 or not select.select([rfd], [], [], left)[0]:
                late = True
                break
            part = os.read(rfd, 4096)
            if not part:
                break
            got += part
    finally:
        os.close(rfd)
        if late:
            os.kill(pid, signal.SIGKILL)
        status = os.waitpid(pid, 0)[1]
    if late:
        return "%s: it did not finish in %d s" % (name, seconds)
    line = got.decode("utf-8", "replace")
    if line.startswith("norun "):
        raise RuntimeError("%s: %s" % (name, line[6:]))
    if status == 0 and line == "ok":
        return None
    if status == 0 and line.startswith("no "):
        return line[3:]
    return "%s: the check ended with no result (status %d)" % (name, status)


def _tool(argv, stdin=b""):
    """A parser of the box on a PR's text -> (rc, stderr), or a reason. In a
    session of its own: at the deadline what it started is ended with it."""
    seconds = bounds()[0]
    p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                         start_new_session=True, preexec_fn=lambda: _cpu_limit(seconds))
    try:
        err = p.communicate(stdin, timeout=seconds)[1]
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        p.wait()
        return None, "%s %s did not finish in %d s" % (argv[0], argv[1], seconds)
    return p.returncode, enc(err)


def _node_check(text):
    with tempfile.TemporaryDirectory(prefix="afm-node-") as d:
        last = ""
        for ext in (".mjs", ".cjs"):
            f = os.path.join(d, "candidate" + ext)
            with open(f, "w", encoding="utf-8", errors="surrogateescape") as fh:
                fh.write(text)
            rc, err = _tool(["node", "--check", f])
            if rc is None:
                return err
            if rc == 0:
                return None
            last = err.strip().splitlines()
            last = next((x for x in last if "Error" in x), last[-1] if last else "node --check failed")
        return last


SQL_DENY = re.compile(r"\b(attach|detach|vacuum|load_extension)\b", re.I)


def _sql_strip_comments(text):
    text = re.sub(r"/\*.*?\*/", " ", text, flags=re.S)
    return re.sub(r"--[^\n]*", " ", text)


def _sql_run(text):
    # In the child too: the comment scan is slow on a text made to be slow.
    if SQL_DENY.search(_sql_strip_comments(text)):
        return "ATTACH/DETACH/VACUUM/load_extension is not allowed in a resolved .sql file"
    deny = {sqlite3.SQLITE_ATTACH, sqlite3.SQLITE_DETACH, sqlite3.SQLITE_PRAGMA, sqlite3.SQLITE_RECURSIVE}

    def auth(action, *_):
        return sqlite3.SQLITE_DENY if action in deny else sqlite3.SQLITE_OK
    con = sqlite3.connect(":memory:")
    try:
        con.set_authorizer(auth)
        con.executescript(text)
    except sqlite3.Error as e:
        return "sqlite: %s" % e
    finally:
        con.close()
    return None


def _sql_check(text):
    return _bounded(lambda: _sql_run(text), "sql")


def _bash_check(text):
    rc, err = _tool(["bash", "-n"], text.encode("utf-8", "surrogateescape"))
    if rc is None:
        return err
    return None if rc == 0 else (err.strip().splitlines() or ["bash -n failed"])[0]


def _json_check(text):
    try:
        json.loads(text, object_pairs_hook=no_dup_keys)
    except (ValueError, Refuse) as e:
        return "json: %s" % e
    return None


def validator(path):
    ext = os.path.splitext(path)[1].lower()
    return {".js": _node_check, ".mjs": _node_check, ".cjs": _node_check,
            ".sql": _sql_check, ".sh": _bash_check, ".json": _json_check}.get(ext)


def has_markers(text):
    return any(ln.startswith(("<<<<<<<", ">>>>>>>")) or ln.rstrip("\r\n") == "=======" for ln in text.splitlines())


# ── JSON: the structural proof ──────────────────────────────────────────────
def no_dup_keys(pairs):
    seen = {}
    for k, v in pairs:
        if k in seen:
            raise Refuse("duplicate key %r" % k)
        seen[k] = v
    return seen


def merge3(b, o, t):
    if o == t:
        return o
    if o == b:
        return t
    if t == b:
        return o
    if isinstance(b, dict) and isinstance(o, dict) and isinstance(t, dict):
        out = {}
        for k in list(b) + [k for k in o if k not in b] + [k for k in t if k not in b and k not in o]:
            if k in b:
                if k not in o or k not in t:
                    raise Refuse("key %r was deleted on one side" % k)
                out[k] = merge3(b[k], o[k], t[k])
            elif k in o and k in t:
                if o[k] != t[k]:
                    raise Refuse("key %r was added on both sides with different values" % k)
                out[k] = o[k]
            else:
                out[k] = o[k] if k in o else t[k]
        return out
    if isinstance(b, list) and isinstance(o, list) and isinstance(t, list):
        if o[:len(b)] != b or t[:len(b)] != b:
            raise Refuse("a list was reordered or had a base element removed")
        ot, tt = o[len(b):], t[len(b):]
        return b + ot + [x for x in tt if x not in ot]
    raise Refuse("both sides changed the same value")


def comma_join(left, right):
    """left + right, with a comma added after left's last value when the
    junction needs one (the 6f3fcaba case: neither side carried the `},`)."""
    li = next((i for i in range(len(left) - 1, -1, -1) if left[i].strip()), None)
    ri = next((i for i in range(len(right)) if right[i].strip()), None)
    if li is None or ri is None:
        return left + right
    lc, rc = left[li].rstrip()[-1], right[ri].lstrip()[0]
    if lc in ",[{:" or rc in "]},":
        return left + right
    ln = left[li]
    body = ln.rstrip("\r\n")
    eol = ln[len(body):]
    stripped = body.rstrip()
    left = left[:li] + [stripped + "," + body[len(stripped):] + eol] + left[li + 1:]
    return left + right


def json_candidates(o, t):
    """Every way to glue the two sides that keeps each side's own text: drop k
    lines of T's shared prefix and j lines of O's shared suffix. The first
    (k, j) is P+Oa+Ta+S; the rest are tried only when that one is not the
    structural merge."""
    p, _, _, s = split(o, t)
    seen = set()
    for k in range(len(p), -1, -1):
        for j in range(len(s), -1, -1):
            left = norm_eol(o[:len(o) - j])
            right = t[k:]
            for cand in (comma_join(left, right), left + right):
                key = "".join(cand)
                if key not in seen:
                    seen.add(key)
                    yield cand


def resolve_json(segs, base, ours, theirs):
    try:
        want = merge3(json.loads(base, object_pairs_hook=no_dup_keys),
                      json.loads(ours, object_pairs_hook=no_dup_keys),
                      json.loads(theirs, object_pairs_hook=no_dup_keys))
    except ValueError as e:
        raise Refuse("a side is not JSON: %s" % e)
    hunks = [i for i, s in enumerate(segs) if s[0] == "hunk"]
    options = [list(json_candidates(segs[i][1], segs[i][3])) for i in hunks]
    total = 1
    for opt in options:
        total *= len(opt)
    if total > 2000:
        raise Refuse("too many hunks to prove (%d candidate texts)" % total)
    for pick in itertools.product(*options):
        parts, h = [], 0
        for s in segs:
            if s[0] == "ok":
                parts.extend(s[1])
            else:
                parts.extend(pick[h])
                h += 1
        text = "".join(parts)
        try:
            got = json.loads(text, object_pairs_hook=no_dup_keys)
        except (ValueError, Refuse):
            continue
        if got == want:
            return text
    raise Refuse("no text union of the two sides parses to the append-only merge")


def resolve_lines(segs):
    parts = []
    for s in segs:
        if s[0] == "ok":
            parts.extend(s[1])
            continue
        _, o, b, t = s
        p, oa, ta, sfx = split(o, t)
        if b != p + sfx:
            raise Refuse("both sides changed the same base lines (not an append-only union)")
        mid = norm_eol(oa) if ta and ta != oa else oa
        parts.extend(p + mid + ([] if ta == oa else ta) + sfx)
    return "".join(parts)


def stage_modes(wt, path):
    r = subprocess.run(["git", "-C", wt, "ls-files", "-u", "--", path],
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    return {ln.split()[0] for ln in enc(r.stdout).splitlines() if ln.strip()}


def cmd_resolve(wt, path):
    modes = stage_modes(wt, path)
    if not modes or not modes <= {"100644", "100755"}:
        print("refused: %s is not a plain file on every side (modes %s)" % (path, " ".join(sorted(modes)) or "none"), file=sys.stderr)
        return 1
    if os.path.islink(os.path.join(wt, path)):
        print("refused: %s is a symlink in the worktree" % path, file=sys.stderr)
        return 1
    base, ours, theirs = stages(wt, path)
    if ours is None or theirs is None:
        print("refused: one side deleted %s, the other edited it" % path, file=sys.stderr)
        return 1
    if base is None:
        base = ""
    segs = merge3_text(base, ours, theirs)
    if not any(s[0] == "hunk" for s in segs):
        print("refused: git merge-file finds no conflict in %s" % path, file=sys.stderr)
        return 1
    check = validator(path)
    if check is not None:
        why = check(theirs)
        if why is not None:
            print("refused: the validator rejects origin's own copy of %s (%s), so it cannot vouch for a union" % (path, why), file=sys.stderr)
            return 1
    is_json = path.lower().endswith(".json")
    try:
        text = resolve_json(segs, base, ours, theirs) if is_json else resolve_lines(segs)
    except Refuse as e:
        print("refused: %s" % e, file=sys.stderr)
        return 1
    if has_markers(text):
        print("refused: the union still carries conflict markers", file=sys.stderr)
        return 1
    if check is not None:
        why = check(text)
        if why is not None:
            print("refused: validator refused: %s" % why, file=sys.stderr)
            return 1
    with open(os.path.join(wt, path), "w", encoding="utf-8", errors="surrogateescape", newline="") as fh:
        fh.write(text)
    print("shape=%s" % ("union-json" if is_json else "union-lines"))
    return 0


# ── diagnose ────────────────────────────────────────────────────────────────
DEF_RES = [
    re.compile(r"^\s*(?:export\s+)?(?:async\s+)?function\s+([\w$]+)"),
    re.compile(r"^\s*(?:function\s+)?([A-Za-z_][\w:-]*)\s*\(\)\s*\{?"),
    re.compile(r"^\s*(?:async\s+)?def\s+(\w+)"),
    re.compile(r"^\s*(?:export\s+)?(?:const|let|var)\s+([\w$]+)\s*="),
    re.compile(r"\bCREATE\s+(?:TABLE|INDEX|VIEW|TRIGGER)\s+(?:IF\s+NOT\s+EXISTS\s+)?([\w.]+)", re.I),
]


def enclosing(lines, upto):
    for i in range(upto - 1, -1, -1):
        for rx in DEF_RES:
            m = rx.search(lines[i])
            if m:
                return "%s (line %d)" % (lines[i].strip()[:120], i + 1)
    return "(no enclosing definition found above it)"


def clip(lines):
    out = [ln.rstrip("\r\n")[:160] for ln in lines[:SIDE_MAX]]
    if len(lines) > SIDE_MAX:
        out.append("... (%d more lines)" % (len(lines) - SIDE_MAX))
    return out or ["(nothing)"]


def cmd_diagnose(wt, path, note):
    base, ours, theirs = stages(wt, path)
    out = ["--- %s ---" % path]
    if ours is None and theirs is None:
        print("\n".join(out + ["shape: the stages could not be read"]))
        return 2
    if ours is None or theirs is None:
        out.append("shape: one side deleted %s, the other edited it (%s deleted it)" %
                   (path, "this branch" if ours is None else "origin"))
        if note:
            out.append("note: " + note)
        print("\n".join(out)[:DIAG_MAX])
        return 0
    segs = merge3_text(base or "", ours, theirs)
    hunks, line, merged = [], 1, []
    for s in segs:
        if s[0] == "ok":
            merged.extend(s[1])
            line += len(s[1])
        else:
            hunks.append((line, s[1], s[2], s[3], len(merged)))
            merged.extend(s[1])
            line += len(s[1])
    shapes = []
    for _, o, b, t, _ in hunks:
        p, _, _, sfx = split(o, t)
        shapes.append("insert-only" if b == p + sfx else ("overlap" if not b else "changed"))
    if base is None:
        shape = "both sides added %s" % path
    elif "changed" in shapes:
        shape = "both sides changed the same base lines"
    elif "overlap" in shapes:
        shape = "both sides inserted overlapping lines at the same point"
    else:
        shape = "both sides inserted at the same point (append-only)"
    out.append("shape: %s; %d conflict hunk(s)" % (shape, len(hunks)))
    if note:
        out.append("note: " + note)
    for start, o, b, t, at in hunks[:3]:
        out.append("hunk at line %d-%d of this branch's copy (%d base line(s) at stake)" % (start, start + max(len(o), 1) - 1, len(b)))
        out.append("in: " + enclosing(merged, at))
        out.append("this branch:")
        out.extend("  " + x for x in clip(o))
        out.append("origin:")
        out.extend("  " + x for x in clip(t))
    if len(hunks) > 3:
        out.append("... and %d more hunk(s)" % (len(hunks) - 3))
    text = "\n".join(out)
    if len(text) > DIAG_MAX:
        text = text[:DIAG_MAX - 14] + "\n... (clipped)"
    print(text)
    return 0


# ── untar ───────────────────────────────────────────────────────────────────
def under(name, declared):
    for d in declared:
        d = d.rstrip("/")
        if name == d or name.startswith(d + "/"):
            return True
    return False


def open_parent(root, parts, create=False):
    """An fd of the directory <root>/<parts>, one component at a time and never
    through a symlink. The caller closes it."""
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    try:
        for p in parts:
            if create:
                try:
                    os.mkdir(p, 0o755, dir_fd=fd)
                except FileExistsError:
                    pass
            nxt = os.open(p, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = nxt
    except BaseException:
        os.close(fd)
        raise
    return fd


def untar_refusal(root, m, parts, declared, files):
    """Why member <m> (path components <parts>) must not be written, or None."""
    if not (m.isreg() or m.isdir()):
        return "%s is not a regular file or a directory" % m.name
    if m.name.startswith("/") or ".." in parts:
        return "%s escapes the tree" % m.name
    if any(p.lower() == ".git" for p in parts):
        return "%s is at or under .git" % m.name
    if not under("/".join(parts), declared):
        return "%s is not under a declared path" % m.name
    real = os.path.realpath(os.path.join(root, *parts))
    if real != root and not real.startswith(root + os.sep):
        return "%s resolves outside the tree (a symlink on the way)" % m.name
    # A symlink INSIDE the tree is refused too: docs/gen -> ../.git is one.
    for i in range(1, len(parts) + 1):
        last = i == len(parts)
        rel = "/".join(parts[:i])
        if rel in files and not last:
            return "%s is under %s, which the archive holds as a file" % (m.name, rel)
        try:
            st = os.lstat(os.path.join(root, rel))
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(st.st_mode):
            return "%s would be written through the symlink %s" % (m.name, rel)
        if stat.S_ISDIR(st.st_mode) != (m.isdir() or not last):
            return "%s: %s is %s in the tree" % (m.name, rel, "a directory" if stat.S_ISDIR(st.st_mode) else "not a directory")
    return None


def cmd_untar(tar, dest, declared):
    try:
        tf = tarfile.open(tar)
    except (OSError, tarfile.TarError) as e:
        print("refused: the archive will not open: %s" % e, file=sys.stderr)
        return 2
    root = os.path.realpath(dest)
    staged = []  # (parent parts, temp name, final name), renamed only at the end
    with tf:
        try:
            members = [(m, [p for p in m.name.split("/") if p not in ("", ".")]) for m in tf.getmembers()]
            files = {"/".join(parts) for m, parts in members if m.isreg()}
            for m, parts in members:
                why = untar_refusal(root, m, parts, declared, files)
                if why:
                    print("refused: " + why, file=sys.stderr)
                    return 1
            for n, (m, parts) in enumerate(members):
                if m.isdir():
                    os.close(open_parent(root, parts, create=True))
                    continue
                tmp = ".afm-untar-%d-%d.tmp" % (os.getpid(), n)
                pfd = open_parent(root, parts[:-1], create=True)
                try:
                    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=pfd)
                finally:
                    os.close(pfd)
                staged.append((parts[:-1], tmp, parts[-1]))
                with os.fdopen(fd, "wb") as out:
                    src = tf.extractfile(m)
                    shutil.copyfileobj(src, out)
                    if out.tell() != m.size:
                        raise tarfile.ReadError("%s is cut short" % m.name)
                    os.fchmod(out.fileno(), (m.mode & 0o755) | 0o600)
            while staged:
                pparts, tmp, final = staged[0]
                pfd = open_parent(root, pparts)
                try:
                    os.rename(tmp, final, src_dir_fd=pfd, dst_dir_fd=pfd)
                finally:
                    os.close(pfd)
                staged.pop(0)
        except (OSError, EOFError, tarfile.TarError) as e:
            print("refused: the archive could not be written: %s" % e, file=sys.stderr)
            return 2
        finally:
            for pparts, tmp, _ in staged:
                try:
                    pfd = open_parent(root, pparts)
                    try:
                        os.unlink(tmp, dir_fd=pfd)
                    finally:
                        os.close(pfd)
                except OSError:
                    pass
    return 0


def main(argv):
    if len(argv) >= 3 and argv[0] == "resolve":
        try:
            return cmd_resolve(argv[1], argv[2])
        except (RuntimeError, OSError) as e:
            print("could not run: %s" % e, file=sys.stderr)
            return 2
    if len(argv) >= 3 and argv[0] == "diagnose":
        try:
            return cmd_diagnose(argv[1], argv[2], argv[3] if len(argv) > 3 else "")
        except (RuntimeError, OSError) as e:
            print("--- %s ---\nshape: could not be read (%s)" % (argv[2], e))
            return 2
    if len(argv) >= 4 and argv[0] == "untar":
        return cmd_untar(argv[1], argv[2], argv[3:])
    print("usage: archie-fm-union.py resolve <wt> <path> | diagnose <wt> <path> [note] | untar <tar> <dest> <path>...", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.dont_write_bytecode = True
    sys.exit(main(sys.argv[1:]))
