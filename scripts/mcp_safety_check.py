"""Validate computer-use-mac MCP tool schemas, annotations, and safety invariants.

TCC-free and safe for CI: starts `computer-use-mac mcp` in default mode and opt-in
mode, inspects `tools/list`, and asserts strict JSON Schema and ToolAnnotations rules.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

REQUIRED_ANNOTATIONS = ("readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint")
VALID_JSON_TYPES = {"object", "array", "string", "integer", "number", "boolean", "null"}

EXPECTED_DEFAULT_TOOLS = {
    "doctor", "list_apps", "list_windows", "focused_window", "get_app_state", "get_tree_page",
    "screenshot", "ocr", "wait_for", "activate_window", "move_window", "resize_window",
    "manage_window", "manage_app", "perform_action", "set_value", "invoke_menu", "clipboard",
    "click", "drag", "scroll", "type_text", "press_key", "run_batch",
}

EXPECTED_READ_ONLY_TOOLS = {
    "doctor", "list_apps", "list_windows", "focused_window",
    "get_app_state", "get_tree_page", "ocr", "wait_for",
}

EXPECTED_DESTRUCTIVE_TOOLS = {
    "click", "drag", "scroll", "type_text", "press_key",
    "set_value", "perform_action", "invoke_menu", "manage_app",
    "run_batch", "run_shell",
}

EXPECTED_NON_DESTRUCTIVE_MUTATORS = {
    "screenshot", "activate_window", "move_window", "resize_window",
    "manage_window", "clipboard", "complete_interaction",
}


def fetch_tools(binary: str, extra_env: dict[str, str] | None = None) -> list[dict]:
    env = os.environ.copy()
    env.pop("COMPUTER_USE_MAC_ENABLE_SHELL", None)
    env.pop("COMPUTER_USE_MAC_NOTIFY_ON_COMPLETE", None)
    if extra_env:
        env.update(extra_env)

    proc = subprocess.Popen(
        [binary, "mcp"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )
    try:
        assert proc.stdin is not None and proc.stdout is not None
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
                "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "safety-check", "version": "1"},
            }},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
        ]
        for r in reqs:
            proc.stdin.write(json.dumps(r) + "\n")
        proc.stdin.flush()

        init_resp = json.loads(proc.stdout.readline())
        if "result" not in init_resp:
            raise RuntimeError(f"initialize failed: {init_resp}")
        list_resp = json.loads(proc.stdout.readline())
        if "result" not in list_resp or "tools" not in list_resp["result"]:
            raise RuntimeError(f"tools/list failed: {list_resp}")
        return list_resp["result"]["tools"]
    finally:
        if proc.stdin:
            proc.stdin.close()
        rc = proc.wait(timeout=5)
        if rc != 0:
            raise RuntimeError(f"MCP server exited with {rc}")


def validate_property_schema(schema: object, path: str, errors: list[str]) -> None:
    if not isinstance(schema, dict):
        errors.append(f"{path}: property schema must be an object")
        return

    if "anyOf" in schema or "oneOf" in schema:
        key = "anyOf" if "anyOf" in schema else "oneOf"
        branches = schema[key]
        if not isinstance(branches, list) or not branches:
            errors.append(f"{path}.{key}: must be a non-empty array")
            return
        for idx, branch in enumerate(branches):
            validate_property_schema(branch, f"{path}.{key}[{idx}]", errors)
        return

    typ = schema.get("type")
    if typ not in VALID_JSON_TYPES:
        errors.append(f"{path}: invalid or missing type {typ!r}")
        return

    if "enum" in schema:
        enum_vals = schema["enum"]
        if not isinstance(enum_vals, list) or not enum_vals:
            errors.append(f"{path}: enum must be a non-empty list")

    if typ == "array":
        if "items" not in schema:
            errors.append(f"{path}: array schema must declare items")
        else:
            validate_property_schema(schema["items"], f"{path}.items", errors)

    if typ == "object":
        props = schema.get("properties")
        if props is not None:
            if not isinstance(props, dict):
                errors.append(f"{path}: properties must be an object")
            else:
                for k, v in props.items():
                    validate_property_schema(v, f"{path}.{k}", errors)
                req = schema.get("required", [])
                if not isinstance(req, list) or not all(isinstance(r, str) for r in req):
                    errors.append(f"{path}: required must be a list of strings")
                else:
                    missing = [r for r in req if r not in props]
                    if missing:
                        errors.append(f"{path}: required keys not in properties: {missing}")


def validate_tool_list(tools: list[dict], mode: str, expected_names: set[str]) -> list[str]:
    errors: list[str] = []
    seen: set[str] = set()

    for idx, tool in enumerate(tools):
        if not isinstance(tool, dict):
            errors.append(f"[{mode}] tool[{idx}] is not an object")
            continue

        name = tool.get("name")
        if not isinstance(name, str) or not name.strip():
            errors.append(f"[{mode}] tool[{idx}] missing non-empty string name")
            continue

        if name in seen:
            errors.append(f"[{mode}] duplicate tool name: {name}")
        seen.add(name)

        desc = tool.get("description")
        if not isinstance(desc, str) or len(desc.strip()) < 8:
            errors.append(f"[{mode}] {name}: description missing or too short")

        # Validate inputSchema
        schema = tool.get("inputSchema")
        if not isinstance(schema, dict):
            errors.append(f"[{mode}] {name}: missing inputSchema object")
        else:
            if schema.get("type") != "object":
                errors.append(f"[{mode}] {name}: inputSchema.type must be 'object'")
            if schema.get("additionalProperties") is not False:
                errors.append(f"[{mode}] {name}: inputSchema.additionalProperties must be false")
            props = schema.get("properties")
            req = schema.get("required")
            if not isinstance(props, dict):
                errors.append(f"[{mode}] {name}: inputSchema.properties must be an object")
            if not isinstance(req, list) or not all(isinstance(r, str) for r in req):
                errors.append(f"[{mode}] {name}: inputSchema.required must be a list of strings")
            elif isinstance(props, dict):
                if len(req) != len(set(req)):
                    errors.append(f"[{mode}] {name}: duplicate keys in required: {req}")
                unknown_req = [r for r in req if r not in props]
                if unknown_req:
                    errors.append(f"[{mode}] {name}: required keys not in properties: {unknown_req}")
                for pk, pv in props.items():
                    validate_property_schema(pv, f"[{mode}] {name}.properties.{pk}", errors)

        # Validate all 4 MCP ToolAnnotations and readOnly/destructive consistency
        ann = tool.get("annotations")
        if not isinstance(ann, dict):
            errors.append(f"[{mode}] {name}: missing annotations object")
            continue
        for k in REQUIRED_ANNOTATIONS:
            if k not in ann:
                errors.append(f"[{mode}] {name}: missing annotation {k}")
            elif not isinstance(ann[k], bool):
                errors.append(f"[{mode}] {name}: annotation {k} must be bool, got {type(ann[k]).__name__}")

        if all(isinstance(ann.get(k), bool) for k in ("readOnlyHint", "destructiveHint")):
            ro = ann["readOnlyHint"]
            dest = ann["destructiveHint"]
            if ro and dest:
                errors.append(f"[{mode}] {name}: inconsistent annotations (readOnlyHint=true AND destructiveHint=true)")
            if name in EXPECTED_READ_ONLY_TOOLS and not (ro is True and dest is False):
                errors.append(f"[{mode}] {name}: expected readOnlyHint=true, destructiveHint=false (got {ro}, {dest})")
            if name in EXPECTED_DESTRUCTIVE_TOOLS and not (ro is False and dest is True):
                errors.append(f"[{mode}] {name}: expected readOnlyHint=false, destructiveHint=true (got {ro}, {dest})")
            if name in EXPECTED_NON_DESTRUCTIVE_MUTATORS and not (ro is False and dest is False):
                errors.append(f"[{mode}] {name}: expected readOnlyHint=false, destructiveHint=false (got {ro}, {dest})")

    if seen != expected_names:
        missing = sorted(expected_names - seen)
        extra = sorted(seen - expected_names)
        errors.append(f"[{mode}] tool set mismatch: missing={missing} extra={extra}")

    return errors


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    binary = str(Path(sys.argv[1]).resolve()) if len(sys.argv) > 1 else str(root / "build" / "computer-use-mac")
    if not Path(binary).is_file():
        print(f"FAIL binary not found: {binary}", file=sys.stderr)
        raise SystemExit(1)

    all_errors: list[str] = []

    default_tools = fetch_tools(binary)
    all_errors.extend(validate_tool_list(default_tools, "default", EXPECTED_DEFAULT_TOOLS))
    print(f"ok   validated {len(default_tools)} default tools (schemas + 4 annotations + safety invariants)")

    optin_tools = fetch_tools(
        binary,
        {
            "COMPUTER_USE_MAC_ENABLE_SHELL": "1",
            "COMPUTER_USE_MAC_NOTIFY_ON_COMPLETE": "1",
        },
    )
    all_errors.extend(
        validate_tool_list(
            optin_tools,
            "opt-in",
            EXPECTED_DEFAULT_TOOLS | {"run_shell", "complete_interaction"},
        )
    )
    print(f"ok   validated {len(optin_tools)} tools with opt-in flags enabled")

    if all_errors:
        for err in all_errors:
            print("FAIL " + err, file=sys.stderr)
        raise SystemExit(1)

    print("MCP SAFETY CHECK PASSED")


if __name__ == "__main__":
    main()
