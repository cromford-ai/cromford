#!/usr/bin/env python3
"""bin/restore-archive.py: the bounded, no-follow tar extractor of
bin/state-restore.sh (BH-9267).

WHY. state-restore extracted a pulled snapshot with plain `tar`: no bound on
bytes, entries or path length, and a symlink to /etc landed in the tree that
restore-merge then reads. An outside audit proposed an extractor that refuses
EVERY symlink, forces directories to 0700 and drops owners. The orchestrator
checkout in every backup tracks relative symlinks (bin/lib/*/module-map.sh ->
../module-map.sh), so that version fails every restore and every standby
refresh, and failover is never eligible. This one keeps what a real tree holds
and refuses what can escape.

Usage:
  restore-archive.py --dest <empty dir> --max-bytes N --max-files N --max-path N
                     --max-header N [--aside NAME=PATH]... < archive.tar

The tar stream is read from stdin, once, in order (tarfile mode "r|").

Rules, per member:
  name      one leading "./" is stripped; empty "." components are dropped.
            Refused: a leading "/", a NUL, any component equal to "..", a name
            longer than --max-path bytes. "..foo", "a..b" and "..." are legal.
  bounds    entries > --max-files, or regular-file bytes > --max-bytes, is a
            refusal, checked BEFORE the member is written. A GNU long-name or
            pax header over --max-header bytes is a refusal before tarfile
            reads it into memory.
  types     directory, regular file, symlink and hard link. A character or
            block device and a FIFO are refused by name.
  parents   opened one component at a time from the root fd with
            O_DIRECTORY|O_NOFOLLOW: a parent that is a symlink is a refusal
            ("parent is a symlink"), so nothing is ever written through one.
            Files open O_CREAT|O_EXCL|O_NOFOLLOW.
  symlinks  the target must be relative, at most --max-path bytes, and its
            lexical path from the link's directory must stay inside the root.
            After the stream, every link made must realpath() inside the root
            (this catches a chain such as x/l -> .. then y -> x/l/..).
  hardlinks the target passes the name rules and must be a regular file this
            run already extracted (no-follow walk).
  metadata  permission bits and sticky (mode & 0o1777; setuid/setgid are
            dropped) and mtimes are kept. Directory modes and mtimes are set
            last, deepest first, as GNU tar does. Owner and group are kept
            only when euid is 0 (name first, numeric fallback), as GNU tar
            does; as non-root they are not set.
  --aside   NAME (an archive-root regular file) is written to PATH instead of
            into --dest.

Exit: 0 extracted. 1 refused: one line "restore-archive: REFUSED <member>:
<reason>" on stderr; what was written so far stays in --dest (a staging dir the
caller discards). 2 bad arguments (including a --dest that is not an existing
empty directory) or a stream it cannot read (corrupt, truncated). It never
writes or deletes anything outside --dest and the --aside paths.
"""
import argparse
import grp
import os
import pwd
import stat
import sys
import tarfile

CHUNK = 1 << 20
DIRFLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC


class Refuse(Exception):
    def __init__(self, member, reason):
        super().__init__(reason)
        self.member = member
        self.reason = reason


HEADER_TYPES = (tarfile.GNUTYPE_LONGNAME, tarfile.GNUTYPE_LONGLINK,
                tarfile.XHDTYPE, tarfile.XGLTYPE, tarfile.SOLARIS_XHDTYPE)


class _Info(tarfile.TarInfo):
    """Records whether the stream ended on its end-of-archive zero block.
    tarfile stops in silence when a stream simply runs out at a header
    boundary, so without this a truncated archive reads as a complete one.

    It also bounds the extended headers (a GNU long name or long link, a pax
    header). tarfile reads such a header into memory whole, BEFORE the member
    it names reaches the name rules, so without a bound one header of many
    GiB is a memory bomb that the path bound never sees. The bound is
    --max-header (knob STATE_RESTORE_MAX_HEADER)."""
    end_marker = False
    header_max = 0           # set by main() from --max-header

    def _proc_member(self, tf):
        if self.type in HEADER_TYPES and _Info.header_max and self.size > _Info.header_max:
            raise Refuse("(extended header)",
                         "header of %d bytes is over %d bytes (max-header, knob STATE_RESTORE_MAX_HEADER)"
                         % (self.size, _Info.header_max))
        return super()._proc_member(tf)

    @classmethod
    def fromtarfile(cls, tf):
        try:
            return super().fromtarfile(tf)
        except tarfile.EOFHeaderError:
            _Info.end_marker = True
            raise


class Extractor:
    def __init__(self, dest, max_bytes, max_files, max_path, aside):
        self.root = os.path.realpath(dest)
        self.rootfd = os.open(self.root, DIRFLAGS)
        self.max_bytes, self.max_files, self.max_path = max_bytes, max_files, max_path
        self.aside = aside
        self.entries = 0
        self.total = 0
        self.regular = set()     # names of regular files this run wrote
        self.symlinks = []       # names of symlinks this run made
        self.dirs = {}           # name -> TarInfo, applied last
        self.is_root = os.geteuid() == 0

    # ---- names ------------------------------------------------------------
    def parts(self, raw, label):
        if raw.startswith("./"):
            raw = raw[2:]
        if "\0" in raw:
            raise Refuse(label, "NUL in name")
        if raw.startswith("/"):
            raise Refuse(label, "absolute name")
        comps = [c for c in raw.split("/") if c not in ("", ".")]
        if ".." in comps:
            raise Refuse(label, "a .. component")
        if len(raw.encode("utf-8", "surrogateescape")) > self.max_path:
            raise Refuse(label, "name longer than %d bytes (max-path, knob STATE_RESTORE_MAX_PATH)" % self.max_path)
        return comps

    # ---- the no-follow walk -------------------------------------------------
    def walk(self, comps, label, create=True):
        """An fd on the parent dir of comps[-1], every component opened with
        O_NOFOLLOW from the root fd. The caller closes it."""
        fd = os.dup(self.rootfd)
        try:
            for c in comps[:-1]:
                try:
                    nfd = os.open(c, DIRFLAGS, dir_fd=fd)
                except FileNotFoundError:
                    if not create:
                        raise Refuse(label, "hard link target is not an extracted regular file")
                    os.mkdir(c, 0o700, dir_fd=fd)
                    nfd = os.open(c, DIRFLAGS, dir_fd=fd)
                except OSError:
                    st = os.stat(c, dir_fd=fd, follow_symlinks=False)
                    if stat.S_ISLNK(st.st_mode):
                        raise Refuse(label, "parent is a symlink")
                    raise Refuse(label, "parent is not a directory")
                os.close(fd)
                fd = nfd
        except BaseException:
            os.close(fd)
            raise
        return fd

    def clear_leaf(self, pfd, leaf, label):
        """Make room for a non-directory member: a duplicate non-dir is
        replaced, a directory is a refusal."""
        try:
            st = os.stat(leaf, dir_fd=pfd, follow_symlinks=False)
        except FileNotFoundError:
            return
        if stat.S_ISDIR(st.st_mode):
            raise Refuse(label, "type clash with a directory")
        os.unlink(leaf, dir_fd=pfd)
        self.regular.discard(label)
        if label in self.symlinks:
            self.symlinks.remove(label)

    def owner(self, m):
        uid, gid = m.uid, m.gid
        if m.uname:
            try:
                uid = pwd.getpwnam(m.uname).pw_uid
            except KeyError:
                pass
        if m.gname:
            try:
                gid = grp.getgrnam(m.gname).gr_gid
            except KeyError:
                pass
        return uid, gid

    # ---- one member -------------------------------------------------------
    def member(self, tf, m):
        label = m.name
        comps = self.parts(m.name, label)
        self.entries += 1
        if self.entries > self.max_files:
            raise Refuse(label, "over the entry bound: more than %d entries (max-files, knob STATE_RESTORE_MAX_FILES)" % self.max_files)
        if m.ischr():
            raise Refuse(label, "character device")
        if m.isblk():
            raise Refuse(label, "block device")
        if m.isfifo():
            raise Refuse(label, "fifo")
        if not (m.isdir() or m.isreg() or m.issym() or m.islnk()):
            raise Refuse(label, "unsupported member type %r" % m.type)
        if m.isreg():
            if self.total + m.size > self.max_bytes:
                raise Refuse(label, "over the byte bound: more than %d bytes (max-bytes, knob STATE_RESTORE_MAX_BYTES)" % self.max_bytes)
            self.total += m.size
        rel = "/".join(comps)
        if not comps:
            if m.isdir():
                return           # the archive's own "." is the root
            raise Refuse(label, "names the root")
        label = rel

        if rel in self.aside:
            if len(comps) != 1 or not m.isreg():
                raise Refuse(label, "the aside member is not a root regular file")
            fd = os.open(self.aside[rel], os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
            self.write(tf, m, fd)
            return

        pfd = self.walk(comps, label)
        leaf = comps[-1]
        try:
            if m.isdir():
                try:
                    os.mkdir(leaf, 0o700, dir_fd=pfd)
                except FileExistsError:
                    st = os.stat(leaf, dir_fd=pfd, follow_symlinks=False)
                    if not stat.S_ISDIR(st.st_mode):
                        raise Refuse(label, "type clash with a directory")
                self.dirs[rel] = m
            elif m.isreg():
                self.clear_leaf(pfd, leaf, rel)
                fd = os.open(leaf, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                             0o600, dir_fd=pfd)
                self.write(tf, m, fd)
                self.regular.add(rel)
            elif m.issym():
                t = m.linkname
                if not t:
                    raise Refuse(label, "empty symlink target")
                if t.startswith("/"):
                    raise Refuse(label, "symlink target is absolute")
                if "\0" in t or len(t.encode("utf-8", "surrogateescape")) > self.max_path:
                    raise Refuse(label, "symlink target longer than %d bytes" % self.max_path)
                lex = os.path.normpath(os.path.join(os.path.dirname(rel), t))
                if lex == ".." or lex.startswith("../"):
                    raise Refuse(label, "symlink target leaves the root")
                self.clear_leaf(pfd, leaf, rel)
                os.symlink(t, leaf, dir_fd=pfd)
                if self.is_root:
                    os.chown(leaf, *self.owner(m), dir_fd=pfd, follow_symlinks=False)
                os.utime(leaf, (m.mtime, m.mtime), dir_fd=pfd, follow_symlinks=False)
                self.symlinks.append(rel)
            else:  # hard link
                tcomps = self.parts(m.linkname, label)
                trel = "/".join(tcomps)
                if not tcomps or trel not in self.regular:
                    raise Refuse(label, "hard link target is not an extracted regular file")
                tfd = self.walk(tcomps, label, create=False)
                try:
                    st = os.stat(tcomps[-1], dir_fd=tfd, follow_symlinks=False)
                    if not stat.S_ISREG(st.st_mode):
                        raise Refuse(label, "hard link target is not an extracted regular file")
                    if trel != rel:
                        self.clear_leaf(pfd, leaf, rel)
                        os.link(tcomps[-1], leaf, src_dir_fd=tfd, dst_dir_fd=pfd, follow_symlinks=False)
                        self.regular.add(rel)
                finally:
                    os.close(tfd)
        finally:
            os.close(pfd)

    def write(self, tf, m, fd):
        try:
            src = tf.extractfile(m)
            while True:
                b = src.read(CHUNK)
                if not b:
                    break
                _write_all(fd, b)
            if self.is_root:
                os.fchown(fd, *self.owner(m))
            os.fchmod(fd, m.mode & 0o1777)
            os.utime(fd, (m.mtime, m.mtime))
        finally:
            os.close(fd)

    # ---- after the stream -------------------------------------------------
    def finish(self):
        for rel in self.symlinks:
            rp = os.path.realpath(os.path.join(self.root, rel))
            if rp != self.root and not rp.startswith(self.root + "/"):
                raise Refuse(rel, "symlink resolves outside the root")
        for rel in sorted(self.dirs, key=lambda r: r.count("/"), reverse=True):
            m = self.dirs[rel]
            comps = rel.split("/")
            pfd = self.walk(comps, rel, create=False)
            try:
                fd = os.open(comps[-1], DIRFLAGS, dir_fd=pfd)
            finally:
                os.close(pfd)
            try:
                if self.is_root:
                    os.fchown(fd, *self.owner(m))
                os.fchmod(fd, m.mode & 0o1777)
                os.utime(fd, (m.mtime, m.mtime))
            finally:
                os.close(fd)


def _write_all(fd, b):
    view = memoryview(b)
    while view:
        n = os.write(fd, view)
        view = view[n:]


def positive(v):
    try:
        n = int(v)
    except ValueError:
        raise argparse.ArgumentTypeError("not an integer: %r" % v)
    if n <= 0:
        raise argparse.ArgumentTypeError("not positive: %r" % v)
    return n


def main():
    ap = argparse.ArgumentParser(prog="restore-archive.py")
    ap.add_argument("--dest", required=True)
    ap.add_argument("--max-bytes", type=positive, required=True)
    ap.add_argument("--max-files", type=positive, required=True)
    ap.add_argument("--max-path", type=positive, required=True)
    ap.add_argument("--max-header", type=positive, required=True)
    ap.add_argument("--aside", action="append", default=[])
    a = ap.parse_args()       # a usage error exits 2
    aside = {}
    for kv in a.aside:
        name, sep, path = kv.partition("=")
        if not sep or not name or not path or "/" in name:
            print("restore-archive: bad --aside %r (want NAME=PATH)" % kv, file=sys.stderr)
            return 2
        aside[name] = path
    try:
        st = os.lstat(a.dest)
        if not stat.S_ISDIR(st.st_mode) or os.listdir(a.dest):
            raise OSError("not an empty directory")
    except OSError as e:
        print("restore-archive: --dest %s is not an existing empty directory (%s)" % (a.dest, e), file=sys.stderr)
        return 2

    x = Extractor(a.dest, a.max_bytes, a.max_files, a.max_path, aside)
    _Info.header_max = a.max_header
    try:
        with tarfile.open(fileobj=sys.stdin.buffer, mode="r|", tarinfo=_Info) as tf:
            for m in tf:
                x.member(tf, m)
        if not _Info.end_marker:
            raise tarfile.ReadError("truncated: no end-of-archive block")
        x.finish()
    except Refuse as r:
        print("restore-archive: REFUSED %s: %s" % (r.member, r.reason), file=sys.stderr)
        return 1
    except (tarfile.TarError, EOFError) as e:
        print("restore-archive: unreadable stream: %s" % e, file=sys.stderr)
        return 2
    except OSError as e:
        print("restore-archive: REFUSED %s: write failed: %s" % (getattr(e, "filename", "") or "?", e), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
