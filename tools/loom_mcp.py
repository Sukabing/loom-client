#!/usr/bin/env python3
"""Local stdio MCP for the opt-in Loom desktop diagnostic mode."""

import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import time
import uuid

ROOT = Path.home() / ".cache" / "loom-debug"
EXECUTABLE = Path.home() / ".local" / "share" / "loom" / "loom"
PROTOCOLS = {"2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"}
OPERATIONS = {
    "start": "Start the installed Linux Loom in local diagnostic mode. Close any ordinary Loom window first.",
    "status": "Read connection and cache status and conversation IDs. Does not return message text.",
    "diagnostics": "Read redacted events for the current Linux client run.",
    "refresh": "Reconnect if needed and run the installed client's synchronization.",
    "open": "Open an existing Loom conversation in the Linux UI.",
    "history": "Pull an existing conversation through the Linux client and return receipt metadata.",
    "send_probe": "Send a visible diagnostic message. Use only in a test conversation explicitly selected by the user.",
}
CONVERSATION = {"open", "history", "send_probe"}


def mailbox():
    ROOT.mkdir(mode=0o700, exist_ok=True)
    info = ROOT.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise RuntimeError("The Loom diagnostic directory must be private and owned by the current user.")
    return ROOT


def tool_list():
    for action, description in OPERATIONS.items():
        properties = {}
        if action in CONVERSATION:
            properties["cid"] = {"type": "string"}
        if action == "send_probe":
            properties["confirm"] = {"type": "boolean", "const": True}
        yield {
            "name": "loom_" + action,
            "description": description,
            "inputSchema": {
                "type": "object",
                "properties": properties,
                "required": list(properties),
                "additionalProperties": False,
            },
        }


def report(action, values, timeout=35):
    root = mailbox()
    request_id = uuid.uuid4().hex
    temporary = root / f"{request_id}.tmp"
    request = root / f"{request_id}.request"
    reply = root / f"{request_id}.reply"
    try:
        temporary.write_text(json.dumps({"action": action, **values}), encoding="utf-8")
        temporary.replace(request)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if reply.is_file():
                return json.loads(reply.read_text(encoding="utf-8"))
            time.sleep(0.1)
        raise RuntimeError("Loom did not reply. Start its diagnostic window with loom_start from a host desktop session.")
    finally:
        temporary.unlink(missing_ok=True)
        request.unlink(missing_ok=True)
        reply.unlink(missing_ok=True)


def call(name, arguments):
    action = name.removeprefix("loom_")
    if action not in OPERATIONS:
        raise ValueError("Unknown tool")
    if action == "start":
        try:
            return report("status", {}, timeout=0.5)
        except RuntimeError:
            root = mailbox()
            if not os.environ.get("DISPLAY") and not os.environ.get("WAYLAND_DISPLAY"):
                raise RuntimeError("No graphical session is available. Start Codex from the desktop terminal.")
            with open(root / "launcher.log", "ab") as log:
                child = subprocess.Popen(
                    [str(EXECUTABLE)], env={**os.environ, "LOOM_DEBUG_MAILBOX": str(root)},
                    stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True,
                )
            try:
                return report("status", {}, timeout=10)
            except RuntimeError as error:
                if child.poll() is not None:
                    raise RuntimeError(f"Loom exited during startup ({child.returncode}). See {root / 'launcher.log'}.") from error
                raise
    if set(arguments) != ({"cid", "confirm"} if action == "send_probe"
                          else {"cid"} if action in CONVERSATION else set()):
        raise ValueError("Invalid tool arguments")
    if action in CONVERSATION and not isinstance(arguments.get("cid"), str):
        raise ValueError("cid must be a string")
    if action == "send_probe":
        if arguments.pop("confirm") is not True:
            raise ValueError("Sending a diagnostic message requires explicit confirmation")
        arguments["probe"] = uuid.uuid4().hex[:8]
    return report(action, arguments)


def respond(message):
    method = message.get("method")
    params = message.get("params") or {}
    if method == "initialize":
        requested = params.get("protocolVersion")
        return {
            "protocolVersion": requested if requested in PROTOCOLS else "2025-06-18",
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "loom-linux", "version": "0.1.0"},
        }
    if method == "ping":
        return {}
    if method == "tools/list":
        return {"tools": list(tool_list())}
    if method == "tools/call":
        try:
            result = call(params["name"], dict(params.get("arguments") or {}))
        except (OSError, ValueError, RuntimeError, KeyError) as error:
            result = {"ok": False, "error": str(error)}
        return {
            "content": [{"type": "text", "text": json.dumps(result, ensure_ascii=False)}],
            "isError": result.get("ok") is False,
        }
    raise KeyError("Method not found")


def main():
    os.umask(0o077)
    for line in sys.stdin:
        try:
            message = json.loads(line)
            if not isinstance(message, dict):
                raise ValueError("Expected an object")
        except ValueError:
            continue
        if "id" not in message:
            continue
        response = {"jsonrpc": "2.0", "id": message["id"]}
        try:
            response["result"] = respond(message)
        except KeyError:
            response["error"] = {"code": -32601, "message": "Method not found"}
        print(json.dumps(response, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
