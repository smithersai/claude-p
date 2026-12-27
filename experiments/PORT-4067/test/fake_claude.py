#!/usr/bin/env python3
"""Synthetic `claude`: records argv, and with FAKE_TURN=1 plays one turn.

It calls no model and no network. It fires the hooks claude-p injected, records
the prompt that was really typed into the terminal, and writes a transcript.
"""
import json, os, pathlib, subprocess, sys, tty

out = pathlib.Path(os.environ["FAKE_OUT"])
tmp = out.with_suffix(".tmp")
tmp.write_text(json.dumps(sys.argv[1:]))
tmp.rename(out)
if os.environ.get("FAKE_TURN") != "1":
    sys.stdin.read()
    sys.exit(0)

tty.setraw(0)
hooks = json.loads(sys.argv[2])["hooks"]
transcript = str(out.with_suffix(".jsonl"))
base = {"session_id": "s-1", "transcript_path": transcript}
pathlib.Path(transcript).touch()


def fire(event, **extra):
    payload = json.dumps({**base, "hook_event_name": event, **extra})
    subprocess.run(["/bin/sh", "-c", hooks[event][0]["hooks"][0]["command"]], input=payload.encode(), check=True)


sys.stdout.write("\x1b[?2004h> ")
sys.stdout.flush()
fire("SessionStart")
typed = b""
while not (typed.endswith(b"\r") and typed.count(b"\x1b[200~") == typed.count(b"\x1b[201~")):
    typed += os.read(0, 65536)
prompt = typed[:-1].replace(b"\x1b[200~", b"").replace(b"\x1b[201~", b"").decode()
out.with_suffix(".prompt").write_text(prompt)
fire("UserPromptSubmit", prompt=prompt)
with open(transcript, "a") as f:
    f.write(json.dumps({"type": "user", "uuid": "u1", "sessionId": "s-1", "message": {"content": prompt}}) + "\n")
    f.write(json.dumps({"type": "assistant", "uuid": "u2", "sessionId": "s-1", "message": {"id": "m1", "model": "fake", "content": [{"type": "text", "text": "done"}], "usage": {"input_tokens": 3, "output_tokens": 1}}}) + "\n")
fire("Stop", stop_hook_active=False, last_assistant_message="done")
while os.read(0, 65536):
    pass
