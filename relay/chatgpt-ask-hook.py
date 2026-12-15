#!/usr/bin/env python3
"""Relays one of ChatGPT's (Codex's) questions to the Notch Pet app.

Set up as a PreToolUse hook on ChatGPT's question tool in Codex's hooks.json,
it hands the question to the app over a local socket before ChatGPT's window
shows it, and waits for the person to click a choice in the notch.

A click comes back as the answer: the question tool is stopped, and ChatGPT is
told what the person chose. Anything else -- the person is in ChatGPT already,
the app is not running, it is not the real app at the other end, the wait runs
out, any error at all -- prints nothing, and ChatGPT then asks in its own
window exactly as it would with no hook.
"""
import ctypes
import json
import os
import socket
import struct
import sys
import time

SOCKET = os.path.expanduser("~/.claude/notch-pet/chatgpt.sock")
APP = "/Applications/Notch Pet.app/Contents/MacOS/NotchPet"
# Shorter than the hook's own timeout (120 s in the hooks.json entry).
WAIT_SECONDS = 110
NAME = "chatgpt-ask"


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
        message = {key: request.get(key) for key in wanted}
        # Whoever ran this hook: the app uses it to tell whether the person
        # is already looking at ChatGPT, whose own prompt then takes over.
        message["pid"] = os.getppid()
        message["kind"] = "question"
        connection.sendall((json.dumps(message) + "\n").encode())

        connection.settimeout(WAIT_SECONDS)
        reply = b""
        while not reply.endswith(b"\n"):
            chunk = connection.recv(4096)
            if not chunk:
                return None
            reply += chunk
        return json.loads(reply)
    except Exception:
        return None
    finally:
        connection.close()


def main():
    try:
        request = json.load(sys.stdin)
    except Exception:
        return

    if not isinstance(request, dict):
        return
    if not str(request.get("tool_name", "")).startswith("request_user_input"):
        return

    note("asked", request)
    reply = ask(request)
    reply = reply if isinstance(reply, dict) else {}
    answers = reply.get("answers")
    questions = (request.get("tool_input") or {}).get("questions")

    # Only a full set of clicked choices counts as an answer.
    if (reply.get("decision") != "answer" or not isinstance(answers, list)
            or not isinstance(questions, list) or len(answers) != len(questions)
            or not all(isinstance(answer, str) and answer for answer in answers)):
        note("left to ChatGPT", request)
        return

    note("answered", request)
    lines = []
    for question, answer in zip(questions, answers):
        asked = ""
        if isinstance(question, dict):
            asked = question.get("title") or question.get("question") or ""
        lines.append("%s -> %s" % (json.dumps(asked, ensure_ascii=False),
                                   json.dumps(answer, ensure_ascii=False)))

    reason = (
        "This is not an error. The user has already answered this question, by "
        "clicking a choice in the Notch Pet app on their Mac, so it was not "
        "shown a second time. Their answer: " + "; ".join(lines) + ". Treat "
        "this as the user's reply and carry on. Do not ask the question again."
    )
    print(json.dumps({
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": reason,
        }
    }, ensure_ascii=False))


if __name__ == "__main__":
    main()
