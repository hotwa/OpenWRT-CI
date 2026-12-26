"""Exercise a real PicoClaw CLI and the firmware chat worker with a local LLM."""
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

WORKER = Path(__file__).resolve().parents[1] / "package/picoclaw/files/usr/libexec/picoclaw-chat-worker"


class Model(BaseHTTPRequestHandler):
    def do_POST(self):
        messages = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["messages"]
        prompt = messages[-1]["content"]
        kind = "chat"
        if prompt.startswith("Provide a concise summary"):
            kind = "part"
        elif prompt.startswith("Merge these two conversation summaries"):
            kind = "merge"
        self.server.calls.append((kind, json.dumps(messages)))
        if kind != "chat":
            time.sleep(0.25)  # Make early CLI exit observable.
        reply = {"role": "assistant", "content": "OK" if kind == "chat" else "summary-sentinel"}
        body = json.dumps({"id": "chatcmpl-test", "object": "chat.completion", "model": "gpt-4o",
                           "choices": [{"index": 0, "finish_reason": "stop", "message": reply}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def check(root, server, binary, worker):
    workspace = root / "workspace"
    spool = root / "chat"
    spool.mkdir()
    config = root / "config.json"
    config.write_text(json.dumps({
        "version": 3,
        "agents": {"defaults": {"workspace": str(workspace), "model_name": "trial",
                                "max_tokens": 32768, "summarize_message_threshold": 20,
                                "summarize_token_percent": 75}},
        "session": {"dimensions": ["chat"], "dm_scope": "per-channel"},
        "model_list": [{"model_name": "trial", "model": "openai/gpt-4o", "enabled": True,
                        "api_base": f"http://127.0.0.1:{server.server_port}/v1"}],
    }))
    (root / ".security.yml").write_text('model_list:\n  "trial:0":\n    api_keys: ["dummy"]\n')
    env = {"PATH": os.environ["PATH"], "HOME": str(root), "PICOCLAW_HOME": str(root),
           "PICOCLAW_CONFIG": str(config), "PICOCLAW_CHAT_SPOOL": str(spool),
           "PICOCLAW_BIN": str(binary)}

    def turn(n, expected):
        server.calls = []
        (spool / f"req_{n}.msg").write_text("Answer OK")
        subprocess.run([worker, "--once"], cwd=root, env=env, timeout=45, check=True)
        output = (spool / f"result_{n}").read_text()
        assert (spool / f"status_{n}").read_text() == "done" and "OK" in output, output
        kinds = [kind for kind, _ in server.calls]
        assert kinds == expected, (kinds, output)

    turn(1, ["chat"])
    sessions = workspace / "sessions"
    history, = sessions.glob("*.jsonl")
    meta, = sessions.glob("*.meta.json")
    # Seed a split summary with a previous summary to carry forward.
    history.write_text(history.read_text() * 10)
    meta.write_text(json.dumps({**json.loads(meta.read_text()), "count": 20, "summary": "previous-marker"}))
    turn(2, ["chat", "part", "part", "merge"])
    assert "previous-marker" in server.calls[1][1]
    saved = json.loads(meta.read_text())
    assert saved["summary"] == "summary-sentinel" and saved["count"] == 4, saved
    assert len(history.read_text().splitlines()) == 4
    turn(3, ["chat"])
    assert "summary-sentinel" in server.calls[0][1]


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            check(Path(tmp), server, Path(sys.argv[1]).resolve(),
                  Path(sys.argv[2]).resolve() if len(sys.argv) > 2 else WORKER)
        finally:
            server.shutdown()
    print("PASS: chat, delayed split summary, persistence and reuse")
