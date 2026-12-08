#!/usr/bin/env python3
"""Exercise the bundled DSH ACP loop using an entirely loopback model and editor."""
import collections
import http.server
import json
import os
from pathlib import Path
import queue
import subprocess
import tempfile
import threading
import time


ROOT = Path(__file__).resolve().parent
STAGED = ROOT / "staged"
FIXTURE_KEY = "aiyoumovie-loopback-fixture"


class Fixture(http.server.BaseHTTPRequestHandler):
    calls = collections.Counter()
    tool_names = set()

    def log_message(self, *args):
        pass

    def reply(self, status, body=b"", content_type="application/json"):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.reply(405)

    def do_DELETE(self):
        self.reply(204)

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/editor":
            if self.headers.get("Authorization") != "Bearer editor-fixture":
                self.reply(401)
                return
            result = self.editor(payload)
            if "id" not in payload:
                self.reply(202)
                return
            self.reply(200, json.dumps({
                "jsonrpc": "2.0", "id": payload["id"], "result": result
            }).encode())
        elif self.path == "/v1/messages":
            if self.headers.get("x-api-key") != FIXTURE_KEY:
                self.reply(401)
                return
            self.messages(payload)
        else:
            self.reply(404)

    def editor(self, payload):
        method = payload["method"]
        self.calls[method] += 1
        if method == "initialize":
            return {
                "protocolVersion": "2025-03-26",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "aiyoumovie-fixture", "version": "0.1.0"}
            }
        if method == "tools/list":
            return {"tools": [{
                "name": "get_project", "description": "Read the current project.",
                "inputSchema": {"type": "object", "properties": {}}
            }]}
        if method == "tools/call" and payload["params"]["name"] == "get_project":
            return {"content": [{"type": "text", "text": "FixtureProject"}]}
        return {}

    def messages(self, payload):
        self.calls["model"] += 1
        names = {item["name"] for item in payload.get("tools", [])}
        self.tool_names.update(names)
        editor_tools = sorted(name for name in names if name.endswith("get_project"))
        if len(editor_tools) != 1:
            self.reply(400)
            return

        tool_step = self.calls["model"] == 1
        if tool_step:
            block = {"type": "tool_use", "id": "toolu_fixture", "name": editor_tools[0], "input": {}}
            delta = {"type": "input_json_delta", "partial_json": "{}"}
        else:
            if "FixtureProject" not in json.dumps(payload.get("messages", [])):
                self.reply(400)
                return
            block = {"type": "text", "text": ""}
            delta = {"type": "text_delta", "text": "Verified FixtureProject."}

        events = [
            ("message_start", {"message": {
                "id": "msg_fixture", "type": "message", "role": "assistant",
                "model": payload["model"], "content": [], "stop_reason": None,
                "stop_sequence": None, "usage": {"input_tokens": 8, "output_tokens": 0}
            }}),
            ("content_block_start", {"index": 0, "content_block": block}),
            ("content_block_delta", {"index": 0, "delta": delta}),
            ("content_block_stop", {"index": 0}),
            ("message_delta", {"delta": {
                "stop_reason": "tool_use" if tool_step else "end_turn",
                "stop_sequence": None
            }, "usage": {"output_tokens": 8}}),
            ("message_stop", {})
        ]
        stream = "".join(
            f"event: {name}\ndata: {json.dumps(dict(value, type=name))}\n\n"
            for name, value in events
        )
        self.reply(200, stream.encode(), "text/event-stream")


def read_lines(source, inbox):
    for line in source:
        inbox.put(line)
    inbox.put(None)


def run(port, home):
    incoming = queue.Queue()
    updates = []
    env = {
        "PATH": "/usr/bin:/bin", "HOME": str(home), "DSH_HOME": str(home / "dsh"),
        "DSH_TELEMETRY_DISABLED": "1", "DSH_PERMISSION_MODE": "read-only",
        "DEEPSEEK_API_KEY": FIXTURE_KEY, "DEEPSEEK_BASE_URL": f"http://127.0.0.1:{port}"
    }
    with (home / "runtime.log").open("w+") as log:
        process = subprocess.Popen([
            STAGED / "bin/node", STAGED / "node_modules/@deepseek-ai/dsh/lib/bin.js",
            "--profile", "acp", "--patch", STAGED / "movie.patch.yml"
        ], cwd=home, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log, text=True)
        threading.Thread(target=read_lines, args=(process.stdout, incoming), daemon=True).start()

        def send(message):
            process.stdin.write(json.dumps(dict(message, jsonrpc="2.0")) + "\n")
            process.stdin.flush()

        def request(rid, method, params):
            send({"id": rid, "method": method, "params": params})
            deadline = time.monotonic() + 40
            while time.monotonic() < deadline:
                try:
                    line = incoming.get(timeout=max(0, deadline - time.monotonic()))
                except queue.Empty:
                    break
                if line is None:
                    break
                message = json.loads(line)
                if message.get("method") == "session/update":
                    updates.append(message["params"]["update"])
                elif message.get("method") == "session/request_permission":
                    raise RuntimeError("Unexpected tool approval request in the editor-only profile.")
                elif message.get("id") == rid:
                    if "error" in message:
                        raise RuntimeError(f"{method} returned {message['error']}")
                    return message["result"]
            raise RuntimeError(f"{method} timed out or ACP exited.")

        try:
            hello = request(1, "initialize", {
                "protocolVersion": 1, "clientCapabilities": {},
                "clientInfo": {"name": "aiyoumovie-probe", "version": "0.1.0"}
            })
            assert hello["protocolVersion"] == 1
            assert hello["agentCapabilities"]["mcpCapabilities"]["http"] is True
            current = request(2, "session/new", {"cwd": str(home), "mcpServers": [{
                "type": "http", "name": "aiyoumovie", "url": f"http://127.0.0.1:{port}/editor",
                "headers": [{"name": "Authorization", "value": "Bearer editor-fixture"}]
            }]})
            session = current["sessionId"]
            done = request(3, "session/prompt", {"sessionId": session, "prompt": [{
                "type": "text", "text": "Read the current project and give its title."
            }]})
            assert done["stopReason"] == "end_turn", done
            assert Fixture.calls["tools/list"] == 1, Fixture.calls
            assert Fixture.calls["tools/call"] == 1, Fixture.calls
            assert Fixture.calls["model"] == 2, Fixture.calls
            assert any(update.get("sessionUpdate") == "tool_call" for update in updates)
            text = "".join(
                update["content"]["text"] for update in updates
                if update.get("sessionUpdate") == "agent_message_chunk" and update.get("content", {}).get("type") == "text"
            )
            assert "Verified FixtureProject." in text
            forbidden = ("bash", "pwsh", "web_search", "web_fetch", "subagent", "write_file", "read_file")
            assert not {name for name in Fixture.tool_names if any(word in name for word in forbidden)}
            request(4, "session/close", {"sessionId": session})
            print("PASS ACP initialize/new/prompt/close, editor MCP discovery and call, loopback model tool result.")
            print("Advertised model tools:", ", ".join(sorted(Fixture.tool_names)))
            print("Session configuration option IDs:", ", ".join(o["id"] for o in current.get("configOptions", [])))
        except Exception as error:
            log.seek(0)
            print(log.read()[-5000:])
            raise error
        finally:
            process.stdin.close()
            try:
                process.wait(timeout=4)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


if __name__ == "__main__":
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        with tempfile.TemporaryDirectory(prefix=".stage.probe.", dir=ROOT) as directory:
            run(server.server_port, Path(directory).resolve())
