#!/usr/bin/env python3
"""Turns Notch Pet's two optional features on or off.

    python3 ~/.claude/notch-pet/switch.py questions on
    python3 ~/.claude/notch-pet/switch.py approvals on
    python3 ~/.claude/notch-pet/switch.py questions off
    python3 ~/.claude/notch-pet/switch.py approvals off

questions   answer Claude's multiple-choice questions from the notch
approvals   Allow or Deny Claude's permission requests from the notch

"on" adds one entry to ~/.claude/settings.json; "off" removes that entry and
nothing else. The file as it was is copied aside first. Claude Code sessions
started afterwards pick the change up.
"""
import json
import os
import shutil
import sys

HOME = os.path.expanduser("~/.claude/notch-pet")
SETTINGS = os.path.expanduser("~/.claude/settings.json")

# Each feature: the tools its entry is matched to, and the script it runs.
FEATURES = {
    "questions": ("AskUserQuestion", "ask-hook.py"),
    "approvals": (None, "approve-hook.py"),
}


def main():
    feature = sys.argv[1] if len(sys.argv) > 1 else ""
    wanted = sys.argv[2] if len(sys.argv) > 2 else ""
    path = sys.argv[3] if len(sys.argv) > 3 else SETTINGS

    if feature not in FEATURES or wanted not in ("on", "off"):
        print("Use: switch.py questions on|off   or   switch.py approvals on|off")
        return 1

    matcher, script = FEATURES[feature]
    command = "python3 " + os.path.join(HOME, script)

    def is_ours(entry):
        return any(hook.get("command") == command for hook in entry.get("hooks", []))

    raw = "{}"
    if os.path.exists(path):
        with open(path) as file:
            raw = file.read()
    settings = json.loads(raw)
    entries = settings.setdefault("hooks", {}).setdefault("PermissionRequest", [])
    was_on = any(is_ours(entry) for entry in entries)

    if (wanted == "on") == was_on:
        print("%s were already %s. Nothing changed." % (feature.capitalize(), wanted))
        return 0

    if wanted == "on":
        entry = {"hooks": [{"type": "command", "command": command, "timeout": 120}]}
        if matcher:
            entry = {"matcher": matcher, **entry}
        entries.append(entry)
    else:
        entries[:] = [entry for entry in entries if not is_ours(entry)]
        # Leave nothing empty behind.
        if not entries:
            del settings["hooks"]["PermissionRequest"]
        if not settings["hooks"]:
            del settings["hooks"]

    if path == SETTINGS and os.path.exists(path):
        os.makedirs(HOME, mode=0o700, exist_ok=True)
        backup = os.path.join(HOME, "settings.before-%s-%s.json" % (feature, wanted))
        shutil.copy2(path, backup)
        os.chmod(backup, 0o600)

    # The file's own indentation, and written whole or not at all.
    indent = 2
    for line in raw.splitlines()[1:]:
        if line.strip():
            indent = len(line) - len(line.lstrip())
            break
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".tmp", "w") as file:
        file.write(json.dumps(settings, indent=indent, ensure_ascii=False) + "\n")
    os.replace(path + ".tmp", path)

    print(
        "%s are %s for Claude sessions you start from now."
        % (feature.capitalize(), wanted.upper())
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
