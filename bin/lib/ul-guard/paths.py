# owner: BH-11950.3
"""The file path rule of bin/untrusted-tool-guard.py. It denies everything until its owner
ticket fills it, so a policy that needs it is closed, not open."""


def check(policy, tool_name, tool_input):
    """A deny reason, or None to allow."""
    return tool_name + " has no rule yet"
