#!/usr/bin/env python3
"""Relays one Claude Code permission request to the Notch Pet app.

Set up as a PermissionRequest hook, it hands the request to the app over a
local socket and waits for the person to click Allow or Deny in the notch.

It can only ever pass on a click. Anything else -- the app is not running,
it is not the real app at the other end, the wait runs out, the reply makes
no sense, any error at all -- prints nothing, and Claude Code then shows its
own permission prompt exactly as it would with no hook.
"""
import ctypes
import json
import os
import socket
import struct
import sys
import time

SOCKET = os.path.expanduser("~/.claude/notch-pet/approve.sock")
APP = "/Applications/Notch Pet.app/Contents/MacOS/NotchPet"
# Shorter than the hook's own timeout (120 s in the settings entry).
WAIT_SECONDS = 110
NAME = "approve"


def note(outcome, request):
    """One line per request: the time, the tool and what came of it."""
    try:
        path = os.path.expanduser("~/.claude/notch-pet/hook.log")
        if os.path.exists(path) and os.path.getsize(path) > 100_000:
            os.remove(path)
        tool = request.get("tool_name") if isinstance(request, dict) else None
        with open(path, "a") as file:
            file.write("%s %s %s -> %s\n" % (
                time.strftime("%Y-%m-%d %H:%M:%S"), NAME, tool, outcome))
    except Exception:
        pass


def other_end_is_the_app(connection):
    """True only when the process holding the socket is the installed app."""
    try:
        # SOL_LOCAL = 0, LOCAL_PEERPID = 2 (macOS).
        pid = struct.unpack("i", connection.getsockopt(0, 2, 4))[0]
        path = ctypes.create_string_buffer(4096)
        libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
        if libproc.proc_pidpath(pid, path, len(path)) <= 0:
            return False
        return os.path.realpath(path.value.decode()) == os.path.realpath(APP)
    except Exception:
        return False


def ask(request):
    if not os.path.exists(SOCKET):
        return None

    connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        connection.settimeout(2)
        connection.connect(SOCKET)
        if not other_end_is_the_app(connection):
            return None

        wanted = ("session_id", "cwd", "tool_name", "tool_input")
        line = json.dumps({key: request.get(key) for key in wanted}) + "\n"
        connection.sendall(line.encode())

        connection.settimeout(WAIT_SECONDS)
        reply = b""
        while not reply.endswith(b"\n"):
            chunk = connection.recv(4096)
            if not chunk:
                return None
            reply += chunk
        return json.loads(reply).get("decision")
    except Exception:
        return None
    finally:
        connection.close()


def main():
    try:
        request = json.load(sys.stdin)
    except Exception:
        return

    # Claude's questions have their own relay (ask-hook.py): allowing one
    # here would send it on unanswered.
    if not isinstance(request, dict) or request.get("tool_name") == "AskUserQuestion":
        return

    note("asked", request)
    decision = ask(request)
    note(decision if decision in ("allow", "deny", "pass") else "no answer", request)

    if decision == "allow":
        answer = {"behavior": "allow"}
    elif decision == "deny":
        answer = {"behavior": "deny", "message": "Denied from Notch Pet."}
    else:
        return

    print(json.dumps({
        "hookSpecificOutput": {
            "hookEventName": "PermissionRequest",
            "decision": answer,
        }
    }))


if __name__ == "__main__":
    main()
