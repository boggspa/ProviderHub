"""Test-only Provider Hub host for Provider Hub Remote's wire test.

A real RemoteServer on two loopback addresses, as the Mac's Devices settings
run it on a LAN and a Tailscale address. It prints the pairing text, approves
the pairing it is shown (as a person would after comparing codes), prints how
the device introduced itself, and answers a sent message with a reply entry
after the send has been acknowledged.
"""
import json
import os
import queue
import sys
import tempfile
import threading
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Source"))
from chat_remote import RemoteServer  # noqa: E402

CHAT = "ab" * 16
SECOND = "cd" * 16
tasks = queue.Queue()


def execute(command):
    if command.get("command") == "send":
        reply = {"role": "assistant", "text": "Echo: " + command["text"]}
        # The reply follows the acknowledgement, as a real turn's would.
        tasks.put(lambda: server.publish({"event": "entry", "chat": command["chat"], "entry": reply}))
    if command.get("command") == "subscribe" and command["chats"] == [SECOND]:
        tasks.put(lambda: server.publish({"event": "snapshot", "chat": SECOND,
                                           "entries": [{"role": "user", "text": "Split transcript"}]}))
    return None


def leave_with_the_test():
    """The wire test holds this process's stdin. When the test process ends,
    even by crashing, the pipe closes and the host goes with it."""
    sys.stdin.buffer.read()
    os._exit(0)


threading.Thread(target=leave_with_the_test, daemon=True).start()

with tempfile.TemporaryDirectory() as directory:
    server = RemoteServer(execute, Path(directory) / "state.json", "remote-wire", dispatch=tasks.put)
    server.start(["127.0.0.1", "::1"], 0)
    server.publish({"event": "chats", "chats": [
        {"id": CHAT, "title": "Wire chat", "status": "Ready", "busy": False},
        {"id": SECOND, "title": "Second chat", "status": "Ready", "busy": False},
    ]})
    server.publish({"event": "snapshot", "chat": CHAT, "entries": [{"role": "user", "text": "Cross-language transcript"}]})
    print(json.dumps(server.bootstrap()), flush=True)
    reported = set()
    while True:
        try:
            tasks.get(timeout=.05)()
        except queue.Empty:
            pass
        status = server.status()
        pending = status["pendingPairing"]
        if pending:
            server.confirm_pairing(pending["identity"], pending["confirmCode"], True)
        for device in status["devices"]:
            if device["identity"] not in reported:
                reported.add(device["identity"])
                print(json.dumps({"paired": {"kind": device.get("kind"), "label": device.get("label")}}), flush=True)
