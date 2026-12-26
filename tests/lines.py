"""Send the server requests that are hard to read. They touch no window."""

import json
import subprocess
import sys


def ping(n, text=""):
    return json.dumps({"jsonrpc": "2.0", "id": n, "method": "ping", "params": {"text": text}})


# It answers every line, then ends with its input.
lines = [ping(1), ping(2, "\ud83d"), ping(3), ping(4).replace('""', "1e999"), ping(5)[:-9], "", ping(6)]
out = subprocess.run([sys.argv[1], "mcp"], input="\n".join(lines) + "\n", capture_output=True, text=True, timeout=10).stdout
answers = [json.loads(line) for line in out.splitlines()]
answered = [a.get("id") for a in answers]
failed = False
for ok, what in [
    (1 in answered and 3 in answered, "requests are answered"),
    (2 in answered, "also one with half an emoji in its text"),
    (4 in answered, "or a number that is too big"),
    (answered == [1, 2, 3, 4, None, 6], "in their order, and a broken line too"),
    ([a.get("id") for a in answers if "error" in a] == [2, 4, None], "with an error for those that cannot be read"),
]:
    print("ok  " if ok else "FAIL", what)
    failed = failed or not ok
sys.exit(failed)
