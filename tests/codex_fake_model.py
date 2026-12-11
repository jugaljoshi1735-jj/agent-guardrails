"""A stand-in Responses API model for `codex exec`, so tests/test_codex_e2e.sh needs no account or network.

Turn 1 asks for one tool call chosen by the scenario; every later turn ends with a short message.
Each request body is appended to <log> as one JSON line, so the test can read the tool output Codex
sent back to the model (which shows whether a hook blocked the call) and any hook continuation prompt.

Usage: codex_fake_model.py <port-file> <log> <scenario: git-reset | patch-env | stop>
The server binds a free port and writes it to <port-file>.
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

PORT_FILE, LOG, SCENARIO = sys.argv[1], sys.argv[2], sys.argv[3]
ENV_PATCH = "*** Begin Patch\n*** Add File: .env\n+API_KEY=from-fake-model\n*** End Patch\n"
turns = {"n": 0}


def first_turn_item(tools: list) -> dict:
    if SCENARIO == "patch-env":
        return {"type": "custom_tool_call", "name": "apply_patch", "input": ENV_PATCH,
                "call_id": "call_1", "id": "ctc_1", "status": "completed"}
    if SCENARIO == "git-reset":
        return {"type": "function_call", "name": "exec_command", "arguments": json.dumps({"cmd": "git reset --hard"}),
                "call_id": "call_1", "id": "fc_1"}
    return final_message()


def final_message() -> dict:
    return {"type": "message", "role": "assistant", "id": "msg_1", "status": "completed",
            "content": [{"type": "output_text", "text": "fake model done", "annotations": []}]}


def sse(event: dict) -> bytes:
    return f"event: {event['type']}\ndata: {json.dumps(event)}\n\n".encode()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"data": [], "models": []}')

    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
        with open(LOG, "a") as f:
            f.write(json.dumps(req) + "\n")
        turns["n"] += 1
        item = first_turn_item(req.get("tools", [])) if turns["n"] == 1 else final_message()
        rid = f"resp_{turns['n']}"
        usage = {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2,
                 "input_tokens_details": {"cached_tokens": 0}, "output_tokens_details": {"reasoning_tokens": 0}}
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        self.wfile.write(sse({"type": "response.created", "response": {"id": rid}}))
        self.wfile.write(sse({"type": "response.output_item.done", "output_index": 0, "item": item}))
        self.wfile.write(sse({"type": "response.completed", "response": {"id": rid, "usage": usage, "output": [item]}}))


server = HTTPServer(("127.0.0.1", 0), Handler)
with open(PORT_FILE, "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
