#!/usr/bin/env python3
# bin/repair-suite-guard.py — PreToolUse Bash hook: a fix round runs only the
# tied tests, never the whole suite (BH-10204).
#
# A CI/gate repair round that runs `npm run build` or `pnpm test:unit` with no
# file argument spends the round on the whole suite. The round has a wrapper,
# bin/verify-repair.sh, that runs the tests tied to the diff and the failed list.
# This hook refuses the full-suite shapes and prints the wrapper command.
#
# WHEN IT ACTS (all must be true; else exit 0 at once):
#   - tool_name is Bash;
#   - env HARNESS_LANE == "fix" or env HARNESS_REPAIR_ROUND == "1";
#   - env REPAIR_SELECT != "0" and env REPAIR_SUITE_GUARD != "0" (unset = on).
#     Knob rows: lib.repair-tests.repair_select / lib.repair-tests.<project>.
#     repair_select and lib.repair-tests[.<project>].repair_suite_guard;
#     registry catalog/lanes.d/_lib.repair-tests.json. bin/agent-call.sh exports
#     an operator row with `lib_env_apply repair-tests "$PROJECT"`.
#
# FULL-SCRIPT NAMES: env REPAIR_GUARD_FULL_SCRIPTS (comma list). Unset: the
# default of that knob in <H>/catalog/lanes.d/_lib.repair-tests.json. That file
# unreadable: FALLBACK_SCRIPTS below (same value as the registry row).
#
# WHAT IS DENIED (no file argument): `npm|pnpm|yarn|bun [run] <script>`, `npm t`
# (= test), `yarn <script>` (implicit run), with <script> in the list and flags
# before it skipped (`pnpm -r test`, `pnpm --filter x test`);
# `npx|bunx [-y] vitest|jest`, `pnpm exec|pnpm dlx|yarn dlx|npm exec vitest|jest`,
# bare `vitest|jest`; the same runners with `playwright test`, bare
# `playwright test`. A file argument is a positional token after the verb (or
# after `--`) that holds `/` or ends in .ts .tsx .js .jsx .mjs .cjs .sh .py.
# A flag value (`-t name`, `--reporter dot`) is not a file.
#
# PARSING (the bin/secret-read-guard.py approach): heredoc bodies are removed,
# the command is split on ; && || | & ( ) and newlines, then leading VAR=val and
# the wrappers sudo/command/env/nohup/time/nice/timeout <n>/rtk are stripped.
# Only the first word of a segment is the verb, so `echo npm run build` and
# `git commit -m "npm run build"` stay allowed.
#
# HOOK CONTRACT: exit 0 allow; exit 2 deny, the reason on stderr. A payload that
# is not JSON, has no tool_name, or crashes the judge: exit 0 plus one line in
# <H>/logs/repair-suite-guard.log. Fail-open by design: this is a policy guard,
# not a security guard, and a crash must not stop every Bash call of a round.
import json
import os
import re
import shlex
import sys
import time

# Code fallback for knob REPAIR_GUARD_FULL_SCRIPTS; the registry row is
# catalog/lanes.d/_lib.repair-tests.json (.libs[].knobs[] env
# REPAIR_GUARD_FULL_SCRIPTS, .default). Keep the two equal.
FALLBACK_SCRIPTS = "build,test,test:unit,test:e2e,test:integration,test:all,e2e,ci"
REGISTRY = os.path.join("catalog", "lanes.d", "_lib.repair-tests.json")

PKG_MANAGERS = {"npm", "pnpm", "yarn", "bun"}
RUNNERS = {"npx", "bunx"}
TEST_TOOLS = {"vitest", "jest"}
WRAPPERS = {"sudo", "command", "env", "nohup", "time", "nice", "timeout"}
SEPARATORS = {";", ";;", "&", "&&", "|", "||", "|&", "(", ")", "\n"}
# Package-manager flags that take a value as the next word.
VALUE_FLAGS = {"--filter", "-F", "--prefix", "-C", "--dir", "--workspace", "-w", "--cwd"}
# Test-runner flags that take a value as the next word (so the value is no file).
RUNNER_VALUE_FLAGS = {"-t", "--testNamePattern", "--reporter", "--config", "-c", "--project",
                      "--shard", "--grep", "-g", "--testPathPattern", "--root", "--dir",
                      "--workers", "-j", "--timeout", "--retries", "--outputFile", "--environment"}
FILE_EXT = (".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".sh", ".py")
ASSIGN = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
HEREDOC = re.compile(r"(?<!<)<<(?!<)(-?)[ \t]*(['\"]?)([A-Za-z0-9_][A-Za-z0-9_.-]*)\2")

H = os.environ.get("HARNESS") or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def full_scripts():
    raw = os.environ.get("REPAIR_GUARD_FULL_SCRIPTS")
    if raw is None:
        raw = FALLBACK_SCRIPTS
        try:
            with open(os.path.join(H, REGISTRY)) as f:
                reg = json.load(f)
            for lib in reg.get("libs", []):
                for k in lib.get("knobs", []):
                    if k.get("env") == "REPAIR_GUARD_FULL_SCRIPTS" and isinstance(k.get("default"), str):
                        raw = k["default"]
        except Exception:
            pass
    return {s.strip() for s in raw.split(",") if s.strip()}


def strip_heredocs(cmd):
    """Drops every heredoc body and its terminator line; keeps the `<<` line."""
    lines = cmd.split("\n")
    out, i = [], 0
    while i < len(lines):
        line = lines[i]
        out.append(line)
        i += 1
        for m in HEREDOC.finditer(line):
            dash, word = m.group(1), m.group(3)
            j = i
            while j < len(lines) and (lines[j].lstrip("\t") if dash else lines[j]) != word:
                j += 1
            if j == len(lines):
                break
            i = j + 1
    return "\n".join(out)


def _split_loose(cmd):
    out = []
    for part in re.split(r"[;&|()\n]+", cmd):
        words = [w.strip("'\"") for w in part.split()]
        if words:
            out.append(words)
    return out


def split_commands(cmd):
    cmd = strip_heredocs(cmd)
    lex = shlex.shlex(cmd, posix=True, punctuation_chars=";&|<>()\n")
    lex.whitespace = " \t\r"
    lex.whitespace_split = True
    try:
        toks = list(lex)
    except ValueError:
        return _split_loose(cmd)
    cur, out = [], []
    for tok in toks:
        if tok in SEPARATORS:
            if cur:
                out.append(cur)
            cur = []
        else:
            cur.append(tok)
    if cur:
        out.append(cur)
    return out


def strip_redirects(words):
    out, i = [], 0
    while i < len(words):
        w = words[i]
        if w and set(w) <= set("<>&|0123456789") and ("<" in w or ">" in w):
            i += 2
            continue
        out.append(w)
        i += 1
    return out


def strip_wrappers(words):
    changed = True
    while words and changed:
        changed = False
        while words and ASSIGN.match(words[0]):
            words, changed = words[1:], True
        if not words:
            break
        verb = os.path.basename(words[0])
        if verb == "rtk":
            words = words[2:] if len(words) > 1 and words[1] == "proxy" else words[1:]
            changed = True
        elif verb in WRAPPERS:
            words = words[1:]
            while words and (words[0].startswith("-") or ASSIGN.match(words[0])):
                opt = words[0]
                words = words[1:]
                if verb in ("nice", "timeout") and opt in ("-n", "-s", "-k") and words:
                    words = words[1:]
            if verb == "timeout" and words:
                words = words[1:]  # the duration
            changed = True
    return words


def is_file(tok):
    return "/" in tok or tok.endswith(FILE_EXT)


def has_file_arg(args):
    """True when a positional token in args names a file."""
    skip = False
    after_dd = False
    for a in args:
        if skip:
            skip = False
            continue
        if not after_dd:
            if a == "--":
                after_dd = True
                continue
            if a.startswith("-"):
                if "=" not in a and a in RUNNER_VALUE_FLAGS:
                    skip = True
                continue
        if is_file(a):
            return True
    return False


def skip_pm_flags(args):
    """Drops package-manager flags (and their values) before the script name."""
    i = 0
    while i < len(args) and args[i].startswith("-"):
        if args[i] in VALUE_FLAGS and "=" not in args[i]:
            i += 2
        else:
            i += 1
    return args[i:]


def skip_y(args):
    while args and args[0] in ("-y", "--yes"):
        args = args[1:]
    return args


def judge_tool(args):
    """args start at the test tool word. Returns a label to deny, or None."""
    if not args:
        return None
    tool = os.path.basename(args[0])
    if tool in TEST_TOOLS:
        return None if has_file_arg(args[1:]) else tool
    if tool == "playwright" and len(args) > 1 and args[1] == "test":
        return None if has_file_arg(args[2:]) else "playwright test"
    return None


def judge_words(words, scripts):
    words = strip_wrappers(strip_redirects(words))
    if not words:
        return None
    verb = os.path.basename(words[0])
    rest = words[1:]
    if verb in TEST_TOOLS or verb == "playwright":
        return judge_tool(words)
    if verb in RUNNERS:
        return judge_tool(skip_y(rest))
    if verb in PKG_MANAGERS:
        rest = skip_pm_flags(rest)
        if not rest:
            return None
        sub = rest[0]
        if (verb == "pnpm" and sub in ("exec", "dlx")) or (verb == "yarn" and sub == "dlx") \
                or (verb == "npm" and sub == "exec"):
            return judge_tool(skip_y(skip_pm_flags(rest[1:])))
        if sub == "run" or sub == "run-script":
            rest = skip_pm_flags(rest[1:])
            if not rest:
                return None
            sub = rest[0]
        elif verb == "npm" and sub == "t":
            sub = "test"
        if sub in scripts and not has_file_arg(rest[1:]):
            return "%s %s" % (verb, sub)
        # `pnpm vitest` / `yarn vitest`: a bare tool name runs the binary.
        if verb in ("pnpm", "yarn") and sub not in scripts \
                and (os.path.basename(sub) in TEST_TOOLS or sub == "playwright"):
            return judge_tool(rest)
    return None


def judge(cmd):
    scripts = full_scripts()
    for words in split_commands(cmd):
        hit = judge_words(words, scripts)
        if hit:
            return hit
    return None


def active():
    if os.environ.get("HARNESS_LANE") != "fix" and os.environ.get("HARNESS_REPAIR_ROUND") != "1":
        return False
    return os.environ.get("REPAIR_SELECT") != "0" and os.environ.get("REPAIR_SUITE_GUARD") != "0"


def log_line(text):
    """Never raises."""
    try:
        d = os.path.join(H, "logs")
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "repair-suite-guard.log"), "a") as f:
            f.write("%s %s\n" % (time.strftime("%Y-%m-%d %H:%M:%SZ", time.gmtime()), text))
    except Exception:
        pass


def main():
    lane = os.environ.get("HARNESS_LANE") or "none"
    try:
        raw = sys.stdin.read()
        payload = json.loads(raw) if raw.strip() else None
        if not isinstance(payload, dict) or not payload.get("tool_name"):
            log_line("repair-suite-guard INERT: payload empty, not JSON, or without tool_name "
                     "(lane=%s)" % lane)
            return 0
        if payload["tool_name"] != "Bash" or not active():
            return 0
        cmd = (payload.get("tool_input") or {}).get("command") or ""
        hit = judge(cmd)
    except Exception as e:
        log_line("repair-suite-guard CRASH %s; allowed (lane=%s)" % (type(e).__name__, lane))
        return 0
    if not hit:
        return 0
    sys.stderr.write('repair-suite-guard: a fix round runs only the tied tests (BH-10204). '
                     'Run "%s/bin/verify-repair.sh" --build <the build dir in your prompt>, '
                     'or name the test files.\n' % H)
    sys.stderr.flush()
    log_line("repair-suite-guard denied %s (lane=%s)" % (hit, lane))
    return 2


if __name__ == "__main__":
    sys.exit(main())
