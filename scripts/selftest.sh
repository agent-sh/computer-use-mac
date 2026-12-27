#!/bin/bash
# TCC-free CI self-test for computer-use-mac.
# Verifies version consistency, doctor --no-tcc, MCP initialize + tools/list
# (24 default tools, 4 annotations on every tool, zero duplicates), CLI --help,
# and exit code 2 on invalid arguments.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${1:-$ROOT/build/computer-use-mac}"
IND_BIN="$ROOT/build/computer-use-mac-indicator"

if [ ! -x "$BIN" ]; then
    echo "FAIL binary not executable: $BIN" >&2
    exit 1
fi

check() {
    local ok="$1"
    local msg="$2"
    if [ "$ok" -eq 0 ]; then
        echo "ok   $msg"
    else
        echo "FAIL $msg" >&2
        exit 1
    fi
}

# 1. --version and manifest version consistency
VER_OUT="$("$BIN" --version)"
VER_JSON="$("$BIN" --version --json)"
python3 - "$ROOT" "$VER_OUT" "$VER_JSON" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
ver_out = sys.argv[2].strip()
ver_json = json.loads(sys.argv[3])
version = ver_json.get("version")
assert version and ver_json.get("name") == "computer-use-mac", f"bad --version --json: {ver_json}"
assert version in ver_out, f"version mismatch: {ver_out!r} vs {version!r}"

plugin_manifest = json.loads((root / "plugins" / "computer-use-mac" / ".claude-plugin" / "plugin.json").read_text())
market_manifest = json.loads((root / ".claude-plugin" / "marketplace.json").read_text())
assert plugin_manifest.get("version") == version, f"plugin.json version {plugin_manifest.get('version')} != {version}"
assert market_manifest["plugins"][0].get("version") == version, f"marketplace.json version != {version}"
print(f"ok   version consistent across binary and manifests ({version})")
PY

# 2. doctor --no-tcc
DOC_OUT="$("$BIN" doctor --no-tcc)"
python3 - "$DOC_OUT" <<'PY'
import json
import sys

doc = json.loads(sys.argv[1])
assert doc.get("readiness") == "tcc_skipped", f"expected tcc_skipped, got {doc.get('readiness')}"
assert doc.get("permissions", {}).get("tcc_skipped") is True, f"permissions.tcc_skipped missing: {doc}"
assert isinstance(doc.get("version"), str) and doc["version"], "missing version"
assert isinstance(doc.get("arch"), str) and doc["arch"], "missing arch"
print(f"ok   doctor --no-tcc returns valid JSON (arch={doc['arch']}, macOS={doc.get('macos_version')})")
PY

# 3. MCP initialize + tools/list (24 default tools, 4 annotations on every tool)
python3 - "$BIN" <<'PY'
import json
import os
import subprocess
import sys

env = os.environ.copy()
env.pop("COMPUTER_USE_MAC_ENABLE_SHELL", None)
env.pop("COMPUTER_USE_MAC_NOTIFY_ON_COMPLETE", None)

proc = subprocess.Popen(
    [sys.argv[1], "mcp"],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
    env=env,
)
try:
    def rpc(req_id, method, params):
        proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params}) + "\n")
        proc.stdin.flush()
        line = proc.stdout.readline()
        assert line, "server closed stdout unexpectedly"
        resp = json.loads(line)
        assert resp.get("id") == req_id, f"mismatched id: {resp}"
        return resp

    init = rpc(1, "initialize", {
        "protocolVersion": "2025-06-18",
        "capabilities": {},
        "clientInfo": {"name": "selftest", "version": "1"},
    })
    assert init["result"]["serverInfo"]["name"] == "computer-use-mac", init
    print("ok   MCP initialize handshake")

    listed = rpc(2, "tools/list", {})["result"]["tools"]
    names = [t["name"] for t in listed]
    expected = {
        "doctor", "list_apps", "list_windows", "focused_window", "get_app_state", "get_tree_page",
        "screenshot", "ocr", "wait_for", "activate_window", "move_window", "resize_window",
        "manage_window", "manage_app", "perform_action", "set_value", "invoke_menu", "clipboard",
        "click", "drag", "scroll", "type_text", "press_key", "run_batch",
    }
    assert len(names) == 24, f"expected 24 default tools, got {len(names)}"
    assert len(set(names)) == 24, f"duplicate tool names detected: {names}"
    assert set(names) == expected, f"tool set mismatch: missing={expected - set(names)} extra={set(names) - expected}"
    print("ok   MCP tools/list exposes all 24 default tools with zero duplicates")

    required_ann = {"readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint"}
    for t in listed:
        ann = t.get("annotations")
        assert isinstance(ann, dict), f"tool {t['name']} missing annotations"
        missing = required_ann - set(ann.keys())
        assert not missing, f"tool {t['name']} missing annotations: {missing}"
        for k in required_ann:
            assert isinstance(ann[k], bool), f"tool {t['name']} annotation {k} is not bool"
    print("ok   every tool declares all 4 boolean MCP ToolAnnotations")
finally:
    proc.stdin.close()
    rc = proc.wait(timeout=5)
    assert rc == 0, f"server exited with {rc}"
PY

# 4. CLI --help checks
"$BIN" --help >/dev/null
check $? "CLI --help exits 0"

for sub in mcp doctor apps windows focused state screenshot ocr menu click drag scroll type press wait clipboard; do
    "$BIN" "$sub" --help >/dev/null
done
echo "ok   all CLI subcommand --help flags exit 0"

# 5. CLI invalid flag / unknown subcommand / invalid value exit code 2
set +e
"$BIN" --not-a-valid-flag >/dev/null 2>&1
rc1=$?
"$BIN" unknown-subcommand-xyz >/dev/null 2>&1
rc2=$?
"$BIN" doctor --not-a-valid-flag >/dev/null 2>&1
rc3=$?
"$BIN" --version --json --bogus >/dev/null 2>&1
rc4=$?
"$BIN" screenshot --format bmp >/dev/null 2>&1
rc5=$?
"$BIN" state --detail bogus >/dev/null 2>&1
rc6=$?
"$BIN" wait bogus >/dev/null 2>&1
rc7=$?
"$BIN" click --button bogus >/dev/null 2>&1
rc8=$?
"$BIN" scroll --direction bogus >/dev/null 2>&1
rc9=$?
"$BIN" clipboard bogus >/dev/null 2>&1
rc10=$?
"$BIN" clipboard write --text foo extraarg >/dev/null 2>&1
rc11=$?
"$BIN" mcp --listen badaddr >/dev/null 2>&1
rc12=$?
set -e

[ "$rc1" -eq 2 ]
check $? "CLI unknown top-level flag exits 2 (got $rc1)"
[ "$rc2" -eq 2 ]
check $? "CLI unknown subcommand exits 2 (got $rc2)"
[ "$rc3" -eq 2 ]
check $? "CLI unknown subcommand flag exits 2 (got $rc3)"
[ "$rc4" -eq 2 ]
check $? "CLI --version --json --bogus exits 2 (got $rc4)"
[ "$rc5" -eq 2 ]
check $? "CLI screenshot --format bmp exits 2 (got $rc5)"
[ "$rc6" -eq 2 ]
check $? "CLI state --detail bogus exits 2 (got $rc6)"
[ "$rc7" -eq 2 ]
check $? "CLI wait bogus exits 2 (got $rc7)"
[ "$rc8" -eq 2 ]
check $? "CLI click --button bogus exits 2 (got $rc8)"
[ "$rc9" -eq 2 ]
check $? "CLI scroll --direction bogus exits 2 (got $rc9)"
[ "$rc10" -eq 2 ]
check $? "CLI clipboard bogus exits 2 (got $rc10)"
[ "$rc11" -eq 2 ]
check $? "CLI clipboard write --text foo extraarg exits 2 (got $rc11)"
[ "$rc12" -eq 2 ]
check $? "CLI mcp --listen badaddr exits 2 (got $rc12)"

# 5b. Downstream build compatibility & plugin skill parity & LEAK-02 no leaked indicator socket on --version
grep -q "visible_only=" "$BIN"
check $? "binary contains visible_only= string for downstream compatibility"
cmp -s "$ROOT/skills/computer-use-mac/SKILL.md" "$ROOT/plugins/computer-use-mac/skills/computer-use-mac/SKILL.md"
check $? "plugin SKILL.md matches top-level skills/computer-use-mac/SKILL.md"
IND_TMP="$(mktemp -d)"
TMPDIR="$IND_TMP" COMPUTER_USE_MAC_INDICATOR=1 "$BIN" --version >/dev/null
LEAKED_SOCKS="$(find "$IND_TMP" -name 'c-*.sock' 2>/dev/null | wc -l | tr -d ' ')"
rm -rf "$IND_TMP"
[ "$LEAKED_SOCKS" -eq 0 ]
check $? "COMPUTER_USE_MAC_INDICATOR=1 --version leaks zero c-*.sock files (got $LEAKED_SOCKS)"

# 6. Indicator CLI self-test if binary is present
if [ -x "$IND_BIN" ]; then
    "$IND_BIN" --help >/dev/null
    check $? "indicator --help exits 0"
    set +e
    "$IND_BIN" --not-a-valid-flag >/dev/null 2>&1
    rc_ind=$?
    set -e
    [ "$rc_ind" -eq 2 ]
    check $? "indicator unknown flag exits 2 (got $rc_ind)"
fi

echo "ALL SELFTEST CHECKS PASSED"
