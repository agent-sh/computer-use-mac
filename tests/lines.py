"""Send the server requests that are hard to read. They touch no window."""

import json
import subprocess
import sys


def ping(n, text=""):
    return json.dumps({"jsonrpc": "2.0", "id": n, "method": "ping", "params": {"text": text}})


# It answers every line, then ends with its input.
lines = [
    ping(1),
    ping(2, "\ud83d"),
    ping(3),
    ping(4).replace('""', "1e999"),
    ping(5)[:-9],
    "",
    ping(6),
    # CU-016 protocol regressions
    json.dumps({"jsonrpc": "2.0", "id": None, "method": "ping"}),
    json.dumps({"jsonrpc": "2.0", "id": 10}),
    json.dumps({"jsonrpc": "2.0", "id": 11, "method": 123}),
    json.dumps({"jsonrpc": "2.0", "id": 12, "method": "ping", "params": [1, 2]}),
    json.dumps({"jsonrpc": "2.0", "id": 13, "method": "tools/call", "params": {"name": "doctor", "arguments": [1, 2, 3]}}),
    json.dumps({"jsonrpc": "2.0", "id": 14, "method": "tools/call", "params": {"name": "doctor", "arguments": None}}),
    # AUDIT-003 JSON-RPC 2.0 version enforcement
    json.dumps({"id": 15, "method": "ping"}),
    json.dumps({"jsonrpc": "1.0", "id": 16, "method": "ping"}),
]
out = subprocess.run([sys.argv[1], "mcp"], input="\n".join(lines) + "\n", capture_output=True, text=True, timeout=10).stdout
answers = [json.loads(line) for line in out.splitlines()]
answered = [a.get("id") for a in answers]
by_id = {a.get("id"): a for a in answers if a.get("id") is not None}
null_errors = [a for a in answers if a.get("id") is None]
failed = False
for ok, what in [
    (1 in answered and 3 in answered, "requests are answered"),
    (2 in answered, "also one with half an emoji in its text"),
    (4 in answered, "or a number that is too big"),
    (answered[:6] == [1, 2, 3, 4, None, 6], "in their order, and a broken line too"),
    ([a.get("id") for a in answers[:6] if "error" in a] == [2, 4, None], "with an error for those that cannot be read"),
    (len(null_errors) == 2 and null_errors[1]["error"]["code"] == -32600, "id: null is rejected with -32600"),
    (by_id[10]["error"]["code"] == -32600 and by_id[11]["error"]["code"] == -32600, "missing or non-string method is rejected with -32600"),
    (by_id[12]["error"]["code"] == -32602, "non-object params is rejected with -32602"),
    (by_id[13]["error"]["code"] == -32602, "non-object non-null params.arguments is rejected with -32602"),
    ("result" in by_id[14] and not by_id[14]["result"].get("isError"), "null params.arguments is treated as empty object"),
    (by_id[15]["error"]["code"] == -32600 and by_id[16]["error"]["code"] == -32600, "missing or non-2.0 jsonrpc version is rejected with -32600"),
]:
    print("ok  " if ok else "FAIL", what)
    failed = failed or not ok
sys.exit(failed)
