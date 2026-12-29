#!/usr/bin/env python3
"""bin/untrusted-tool-guard.py <policy-file>: the PreToolUse hook of a session
that reads outside text (BH-11966). bin/lib/untrusted-lane.sh wires it.

stdin is the CLI's hook payload. Exit 0 lets the tool run, exit 2 denies it
with the reason on stderr. Everything that is not a clear yes is a deny: a tool
the policy does not list, a tool with no rule here, a bad payload or policy, a
rule module that is missing, fails or answers anything but None.

  Bash with commands ["*"] and egress stage|required   allowed
  any other Bash                                       lib/ul-guard/commands.py
  file tools                                           lib/ul-guard/paths.py
Each module exports check(policy, tool_name, tool_input): a deny reason or None.
"""

FILE_TOOLS = ("Read", "Write", "Edit", "MultiEdit", "NotebookEdit", "Glob", "Grep", "LS")


def rule(name):
    """The check() of lib/ul-guard/<name>.py, loaded by path beside this file."""
    import importlib.util
    import os

    here = os.path.dirname(os.path.realpath(__file__))
    path = os.path.join(here, "lib", "ul-guard", name + ".py")
    spec = importlib.util.spec_from_file_location("ul_guard_" + name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod.check


def decide(policy, payload):
    """None to allow, else a value that says why not."""
    tool, args = payload["tool_name"], payload["tool_input"]
    if not isinstance(tool, str) or not isinstance(args, dict):
        return "the hook payload is malformed"
    if tool not in policy["tools"].split(","):
        return "this session's policy does not allow the tool " + tool
    if tool == "Bash":
        if policy.get("commands") == ["*"] and policy["egress"] in ("stage", "required"):
            return None
        return rule("commands")(policy, tool, args)
    if tool in FILE_TOOLS:
        return rule("paths")(policy, tool, args)
    return "no rule covers the tool " + tool


def main():
    try:
        import json
        import sys

        with open(sys.argv[1], encoding="utf-8") as fh:
            policy = json.load(fh)
        why = decide(policy, json.load(sys.stdin))
        if why is None:
            return 0
        if not isinstance(why, str) or not why:
            why = "the rule gave no clear answer"
    except BaseException as err:  # a SystemExit in a module is a fault too
        why = "the tool guard failed (" + type(err).__name__ + ")"
    try:
        sys.stderr.write("BLOCKED by the untrusted-input policy: " + why + ". Do not retry it another way.\n")
    except BaseException:
        pass
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
