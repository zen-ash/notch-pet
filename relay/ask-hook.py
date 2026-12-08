#!/usr/bin/env python3
"""Relays Claude's questions (the AskUserQuestion tool) to the Notch Pet app.

Set up as a PermissionRequest hook matched to AskUserQuestion, it hands the
questions to the app over a local socket and waits for the person to click
their answers in the notch.

It can only ever pass on answers to a question, and only answers that are
choices the question offered. It never answers any other tool. Anything else
-- the app is not running, it is not the real app at the other end, the wait
runs out, the reply makes no sense, any error at all -- prints nothing, and
Claude Code then asks the question itself exactly as it would with no hook.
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
EVENTS = ("PermissionRequest", "PreToolUse")
NAME = "ask"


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


def checked(questions, answers):
    """The answers, if each question has one made only of its own choices."""
    if not isinstance(answers, dict) or len(answers) != len(questions):
        return None

    for question in questions:
        text = question.get("question")
        given = answers.get(text)
        labels = [option.get("label") for option in question.get("options", [])]
        if not isinstance(given, str) or not given:
            return None

        if given in labels:
            continue

        # Several choices arrive joined with commas, each one a real choice.
        parts = [part.strip() for part in given.split(",")]
        if not question.get("multiSelect") or not all(part in labels for part in parts):
            return None

    return answers


def output_for(request, reply):
    """What to print for Claude Code, or None to leave the question to it."""
    if request.get("tool_name") != "AskUserQuestion":
        return None
    if not isinstance(reply, dict) or reply.get("decision") != "answer":
        return None

    asked = request.get("tool_input")
    if not isinstance(asked, dict) or not isinstance(asked.get("questions"), list):
        return None

    answers = checked(asked["questions"], reply.get("answers"))
    if answers is None:
        return None

    answered = dict(asked)
    answered["answers"] = answers
    event = request.get("hook_event_name")

    if event == "PreToolUse":
        specific = {
            "hookEventName": "PreToolUse",
            "permissionDecision": "allow",
            "updatedInput": answered,
        }
    else:
        specific = {
            "hookEventName": "PermissionRequest",
            "decision": {"behavior": "allow", "updatedInput": answered},
        }

    return {"hookSpecificOutput": specific}


def main():
    try:
        request = json.load(sys.stdin)
    except Exception:
        return

    if not isinstance(request, dict) or request.get("tool_name") != "AskUserQuestion":
        return
    if request.get("hook_event_name") not in EVENTS:
        return

    note("asked", request)
    result = output_for(request, ask(request))
    note("answered" if result is not None else "left to Claude", request)
    if result is not None:
        print(json.dumps(result))


if __name__ == "__main__":
    main()
