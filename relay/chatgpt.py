#!/usr/bin/env python3
"""Turns Notch Pet's part in ChatGPT's requests on or off.

    python3 ~/.claude/notch-pet/chatgpt.py on
    python3 ~/.claude/notch-pet/chatgpt.py off

"on" adds two entries to Codex's hooks.json (~/.codex/hooks.json):

  - one sends ChatGPT's permission requests to the Notch Pet app, for Allow
    and Deny in the notch;
  - one sends ChatGPT's questions there, to be answered by a click.

"off" removes those two entries and nothing else. The file as it was is copied
aside first.

ChatGPT does not run a new hook until you have reviewed and trusted it: after
"on", open ChatGPT, go to Settings > Hooks, and trust each one.
"""
import json
import os
import shutil
import sys

HOME = os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex")
HOOKS = os.path.join(HOME, "hooks.json")
BACKUP = os.path.expanduser("~/.claude/notch-pet/codex-hooks.before-approvals.json")
SCRIPTS = os.path.expanduser("~/.claude/notch-pet/")

# The event, what it is for, and the entry itself.
ENTRIES = [
    ("PermissionRequest", "Allow / Deny", {
        "hooks": [{"type": "command", "timeout": 120,
                   "command": "python3 " + SCRIPTS + "chatgpt-approve-hook.py"}],
    }),
    ("PreToolUse", "answering questions", {
        "matcher": "^request_user_input",
        "hooks": [{"type": "command", "timeout": 120,
                   "command": "python3 " + SCRIPTS + "chatgpt-ask-hook.py"}],
    }),
]
OURS = {entry["hooks"][0]["command"] for _event, _what, entry in ENTRIES}


def is_ours(entry):
    return isinstance(entry, dict) and any(
        isinstance(hook, dict) and hook.get("command") in OURS
        for hook in entry.get("hooks", []))


def main():
    wanted = sys.argv[1] if len(sys.argv) > 1 else ""
    path = sys.argv[2] if len(sys.argv) > 2 else HOOKS

    if wanted not in ("on", "off"):
        print("Say which: chatgpt.py on   or   chatgpt.py off")
        return 1

    existed = os.path.exists(path)
    if not existed and wanted == "off":
        print("Notch Pet's ChatGPT hooks were already off. Nothing changed.")
        return 0
    if not existed and not os.path.isdir(os.path.dirname(path)):
        print("No Codex folder at %s: open ChatGPT once first." % os.path.dirname(path))
        return 1

    raw = ""
    if existed:
        with open(path) as file:
            raw = file.read()
    settings = json.loads(raw) if raw.strip() else {}
    if not isinstance(settings, dict) or not isinstance(settings.get("hooks", {}), dict):
        print("%s is not in the form this script knows. Nothing changed." % path)
        return 1
    hooks = settings.setdefault("hooks", {})

    changed = []
    for event, what, entry in ENTRIES:
        entries = hooks.get(event, [])
        if not isinstance(entries, list):
            print("%s is not in the form this script knows. Nothing changed." % path)
            return 1
        is_on = any(is_ours(one) for one in entries)
        if wanted == "on" and not is_on:
            hooks.setdefault(event, []).append(entry)
            changed.append(what)
        elif wanted == "off" and is_on:
            entries[:] = [one for one in entries if not is_ours(one)]
            if not entries:
                del hooks[event]
            changed.append(what)

    if not changed:
        print("Notch Pet's ChatGPT hooks were already %s. Nothing changed." % wanted)
        return 0

    if existed and path == HOOKS:
        shutil.copy2(path, BACKUP)
        os.chmod(BACKUP, 0o600)

    # The file's own indentation, and written whole or not at all.
    indent = 2
    for line in raw.splitlines()[1:]:
        if line.strip():
            indent = len(line) - len(line.lstrip())
            break
    ending = "\n" if raw.endswith("\n") or not existed else ""
    with open(path + ".tmp", "w") as file:
        file.write(json.dumps(settings, indent=indent, ensure_ascii=False) + ending)
    os.replace(path + ".tmp", path)

    if wanted == "on":
        print("Added for ChatGPT: " + ", ".join(changed) + ".")
        print("ChatGPT skips a new hook until you trust it:")
        print("  open ChatGPT, go to Settings > Hooks, and review and trust each one.")
    else:
        print("Removed for ChatGPT: " + ", ".join(changed) + ".")
    return 0


if __name__ == "__main__":
    sys.exit(main())
