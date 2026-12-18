"""Exercise a staged release over ACP v2, with no account or external servers.

Run with python3 tools/check/acp-lifecycle.py /path/to/release/nodecode.
Only the foreground gateway started here can be stopped or killed.
"""
import json
import queue
import signal
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


def mcp_server():
    for line in sys.stdin:
        request = json.loads(line)
        if "id" not in request:
            continue
        result = {"tools": []}
        if request["method"] == "initialize":
            result = {
                "protocolVersion": request["params"]["protocolVersion"],
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "local", "version": "1"},
            }
        print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)


class Model(BaseHTTPRequestHandler):
    """The first turn waits for cancellation. Two more turns exercise the layer."""

    def do_POST(self):
        messages = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["messages"]
        delta = {"role": "assistant", "content": "done"}
        if messages[-1]["role"] != "tool":
            if self.server.phase == "freeze":
                self.server.started.set()
                self.server.finished.wait(120)
                return
            form = self.server.phase
            delta = {"role": "assistant", "tool_calls": [{
                "index": 0, "type": "function", "id": "proof-" + str(len(self.server.forms)),
                "function": {"name": "eval", "arguments": json.dumps({"form": form})},
            }]}
            self.server.forms.append(form)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        finish = "tool_calls" if "tool_calls" in delta else "stop"
        for part, reason in [(delta, None), ({}, finish)]:
            choice = {"index": 0, "delta": part, "finish_reason": reason}
            self.wfile.write(("data: " + json.dumps({"choices": [choice]}) + "\n\n").encode())
        self.wfile.write(b"data: [DONE]\n\n")


def eventually(check, timeout=15):
    until = time.monotonic() + timeout
    while not check():
        if time.monotonic() >= until:
            raise TimeoutError(check)
        time.sleep(0.05)


def exercise(agent, gateway, profile, model):
    inbox = queue.Queue()

    def read():
        for line in agent.stdout:
            inbox.put(json.loads(line))
        inbox.put(None)

    threading.Thread(target=read, daemon=True).start()

    def send(number, method, **params):
        msg = {"jsonrpc": "2.0", "method": method, "params": params}
        if number is not None:
            msg["id"] = number
        print(json.dumps(msg), file=agent.stdin, flush=True)

    def wait(number=None, title=None, idle=None):
        deadline = time.monotonic() + 40
        while True:
            msg = inbox.get(timeout=max(0, deadline - time.monotonic()))
            if msg is None or "error" in msg:
                raise RuntimeError(msg)
            update = msg.get("params", {}).get("update", {})
            if number is not None and msg.get("id") == number:
                return msg["result"]
            if title and update.get("title") == title:
                return
            if update.get("state") == "idle":
                assert idle and update["stopReason"] == idle, update
                return

    send(1, "initialize", protocolVersion=2, info={"name": "check", "version": "1"}, capabilities={})
    wait(1)
    servers = [dict(name=f"local{i}", type="stdio", command=sys.executable,
                    args=[str(Path(__file__).resolve()), "--mcp"], env=[]) for i in range(6)]
    send(2, "session/new", cwd=str(profile.parent), mcpServers=servers)
    sid = wait(2)["sessionId"]

    def launches(count):
        logs = list((profile / "mcp").glob(f"session-{sid}--local*.stderr.log"))
        return len(logs) == len(servers) and all(f.read_text().count("launched") >= count for f in logs)

    def prompt(number, text):
        send(number, "session/prompt", sessionId=sid, prompt=[{"type": "text", "text": text}])
        assert wait(number)["messageId"]

    eventually(lambda: launches(1))
    prompt(3, "wait for stop")
    assert model.started.wait(15)
    assert json.loads((profile / "history.db.owner").read_text())["pid"] == gateway.pid
    gateway.send_signal(signal.SIGSTOP)
    wait(title="Reconnecting to Nodecode")
    send(None, "session/cancel", sessionId=sid)
    eventually(lambda: list(profile.glob("history.db.stop-*")))
    gateway.kill()
    gateway.wait(5)
    wait(idle="cancelled")
    wait(title="Nodecode reconnected")
    eventually(lambda: launches(2))
    assert not list(profile.glob("history.db.stop-*"))

    define = "(defun acp-lifecycle-proof () 4217)"
    call = "(acp-lifecycle-proof)"
    model.phase = define
    prompt(4, "keep a definition")
    wait(idle="end_turn")
    send(5, "_nodecode/organism/restart", when="idle")
    wait(5)
    wait(title="Reconnecting to Nodecode")
    wait(title="Nodecode reconnected")
    eventually(lambda: launches(3))
    model.phase = call
    prompt(6, "read the definition")
    wait(idle="end_turn")
    assert model.forms == [define, call], model.forms
    db = sqlite3.connect(f"file:{profile}/history.db?mode=ro", uri=True)
    try:
        rows = db.execute("SELECT kind, payload FROM events WHERE session_id=? ORDER BY log_position",
                          (sid,)).fetchall()
        ends = [kind for kind, _ in rows if kind in
                ("turn.started", "turn.completed", "turn.cancelled", "turn.failed")]
        assert ends == ["turn.started", "turn.cancelled", "turn.started", "turn.completed",
                        "turn.started", "turn.completed"], ends
        results = [json.loads(body)["result"] for kind, body in rows if kind == "turn.tool_result"]
        assert len(results) == 2 and results[1] == "4217", results
    finally:
        db.close()


def run(binary, home, model):
    profile = home / "profile"
    (profile / "cells").mkdir(parents=True)
    (profile / "cells" / "nodecode-mcp").symlink_to(binary.parent / "src/cells/mcp")
    provider = {"base_url": f"http://127.0.0.1:{model.server_port}/v1", "api_key": "test",
                "sdk": "openai-completions", "models": {"proof": {"context": 32000}}}
    config = {"general": {"default_model": {"provider": "loop", "model": "proof"}},
              "welcome": {"note": False}, "update": {"mode": "off"}, "providers": {"loop": provider}}
    (profile / "config.jsonc").write_text(json.dumps(config))
    env = dict(HOME=str(home), NODECODE_HOME=str(profile), PATH="/usr/bin:/bin:/usr/sbin:/sbin",
               GIT_AUTHOR_NAME="test", GIT_AUTHOR_EMAIL="test@example.invalid",
               GIT_COMMITTER_NAME="test", GIT_COMMITTER_EMAIL="test@example.invalid")
    gateway = subprocess.Popen([binary, "serve"], env=env, cwd=home, start_new_session=True)
    try:
        owner = profile / "history.db.owner"
        eventually(lambda: owner.exists() and '"port"' in owner.read_text())
        agent = subprocess.Popen([binary, "acp"], env=env, cwd=home, text=True,
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        try:
            exercise(agent, gateway, profile, model)
        finally:
            agent.stdin.close()
            try:
                agent.wait(15)
            except subprocess.TimeoutExpired:
                agent.kill()
                agent.wait()
                raise
        assert agent.returncode == 0
    finally:
        if gateway.poll() is None:
            gateway.kill()
            gateway.wait()
        model.finished.set()
        model.shutdown()


if __name__ == "__main__":
    if sys.argv[1] == "--mcp":
        mcp_server()
    else:
        with tempfile.TemporaryDirectory(prefix="acp-proof-") as directory, \
                ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
            server.phase = "freeze"
            server.started = threading.Event()
            server.finished = threading.Event()
            server.forms = []
            threading.Thread(target=server.serve_forever, daemon=True).start()
            run(Path(sys.argv[1]).resolve(strict=True), Path(directory), server)
        print("ACP lifecycle passed with one client, two restarts and six local MCP servers")
