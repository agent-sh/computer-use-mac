"""Reproducible latency and payload-size benchmark for computer-use-mac.

Launches tests/fixture_app.swift in background (.accessory) mode and measures
min / p50 / p95 / max latency and wire payload size across core MCP tools.
"""

from __future__ import annotations

import argparse
import json
import math
import subprocess
import sys
import time
from pathlib import Path


def percentile(values: list[float], p: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    idx = max(0, min(len(ordered) - 1, math.ceil((p / 100.0) * len(ordered)) - 1))
    return ordered[idx]


class MCPBenchClient:
    def __init__(self, binary: str) -> None:
        self.proc = subprocess.Popen(
            [binary, "mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.seq = 0

    def call_raw(self, tool: str, args: dict) -> tuple[dict, float, int]:
        self.seq += 1
        req = {
            "jsonrpc": "2.0",
            "id": self.seq,
            "method": "tools/call",
            "params": {"name": tool, "arguments": args},
        }
        assert self.proc.stdin is not None and self.proc.stdout is not None
        t0 = time.perf_counter()
        self.proc.stdin.write(json.dumps(req) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        if not line:
            stderr = self.proc.stderr.read() if self.proc.stderr else ""
            raise RuntimeError(f"server closed during {tool}: {stderr}")
        parsed = json.loads(line)
        result = parsed["result"]
        if result.get("isError"):
            raise RuntimeError(f"benchmark tool {tool} failed: {result['content'][0]['text']}")
        return result, elapsed_ms, len(line.encode("utf-8"))

    def close(self) -> None:
        if self.proc.stdin:
            try:
                self.proc.stdin.close()
            except OSError:
                pass
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=2)


def ensure_fixture(root: Path) -> Path:
    src = root / "tests" / "fixture_app.swift"
    out = root / "build" / "fixture-app"
    out.parent.mkdir(parents=True, exist_ok=True)
    if not out.is_file() or out.stat().st_mtime < src.stat().st_mtime:
        subprocess.run(
            ["swiftc", "-O", "-swift-version", "5", str(src), "-o", str(out)],
            check=True,
        )
    return out


def run_case(client: MCPBenchClient, label: str, tool: str, args_or_fn, warmup: int, iters: int) -> dict:
    def next_args(last_res: dict | None) -> dict:
        return args_or_fn(last_res) if callable(args_or_fn) else args_or_fn

    last_res: dict | None = None
    for _ in range(warmup):
        last_res, _, _ = client.call_raw(tool, next_args(last_res))

    times: list[float] = []
    wire_sizes: list[int] = []
    struct_sizes: list[int] = []
    for _ in range(iters):
        res, ms, wire_b = client.call_raw(tool, next_args(last_res))
        last_res = res
        times.append(ms)
        wire_sizes.append(wire_b)
        sc = res.get("structuredContent", {})
        struct_sizes.append(len(json.dumps(sc, separators=(",", ":")).encode("utf-8")))

    return {
        "name": label,
        "tool": tool,
        "iterations": iters,
        "min_ms": round(min(times), 2),
        "p50_ms": round(percentile(times, 50), 2),
        "p95_ms": round(percentile(times, 95), 2),
        "max_ms": round(max(times), 2),
        "wire_bytes": round(sum(wire_sizes) / len(wire_sizes)),
        "structured_bytes": round(sum(struct_sizes) / len(struct_sizes)),
    }


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="Benchmark computer-use-mac MCP tools.")
    parser.add_argument("binary", nargs="?", default=str(root / "build" / "computer-use-mac"))
    parser.add_argument("--iterations", type=int, default=10, help="Measured iterations per benchmark (default: 10)")
    parser.add_argument("--warmup", type=int, default=2, help="Warmup iterations per benchmark (default: 2)")
    parser.add_argument("--json", action="store_true", help="Emit JSON only")
    args = parser.parse_args()

    binary = str(Path(args.binary).resolve())
    fixture_bin = ensure_fixture(root)

    client = MCPBenchClient(binary)
    fixture_proc: subprocess.Popen | None = None
    try:
        doc_res, _, _ = client.call_raw("doctor", {})
        doc = doc_res["structuredContent"]
        has_ax = bool(doc.get("accessibility"))
        has_sr = bool(doc.get("screen_recording"))
        if not has_ax:
            print("SKIP bench: Accessibility permission not granted", file=sys.stderr)
            raise SystemExit(0)

        fixture_proc = subprocess.Popen(
            [str(fixture_bin), "--timeout", "180"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        assert fixture_proc.stdout is not None
        info = json.loads(fixture_proc.stdout.readline())
        wid = int(info["window_id"])
        time.sleep(0.25)

        def diff_args(last_res: dict | None) -> dict:
            if last_res is not None:
                prev = last_res.get("structuredContent", {}).get("snapshot_id")
                if prev:
                    return {"window_id": wid, "diff_against": prev}
            seed, _, _ = client.call_raw("get_app_state", {"window_id": wid})
            return {"window_id": wid, "diff_against": seed["structuredContent"]["snapshot_id"]}

        cases: list[tuple[str, str, object]] = [
            ("list_windows", "list_windows", {}),
            ("focused_window", "focused_window", {}),
            ("get_app_state (full)", "get_app_state", {"window_id": wid, "tree_detail": "full"}),
            ("get_app_state (compact)", "get_app_state", {"window_id": wid}),
            ("get_app_state (visible_only)", "get_app_state", {"window_id": wid, "visible_only": True}),
            ("get_app_state (interactive_only)", "get_app_state", {"window_id": wid, "interactive_only": True}),
            ("get_app_state (diff_against)", "get_app_state", diff_args),
        ]

        if has_sr:
            cases.extend([
                ("screenshot (jpeg)", "screenshot", {"window_id": wid, "format": "jpeg", "quality": 80}),
                ("screenshot (png)", "screenshot", {"window_id": wid, "format": "png"}),
                ("screenshot (som)", "screenshot", {"window_id": wid, "annotate": True, "format": "jpeg", "quality": 80}),
                (
                    "screenshot (region)",
                    "screenshot",
                    {
                        "window_id": wid,
                        "region": {"x": 20, "y": 40, "width": 260, "height": 120},
                        "relative": True,
                        "format": "jpeg",
                        "quality": 80,
                    },
                ),
                ("ocr (accurate)", "ocr", {"window_id": wid, "accurate": True}),
                ("ocr (fast)", "ocr", {"window_id": wid, "accurate": False}),
            ])

        cases.append((
            "press_key (background)",
            "press_key",
            {"window_id": wid, "key": "f19", "delivery": "background"},
        ))

        results = []
        for label, tool, tool_args in cases:
            # Keep OCR/screenshot iterations reasonable while still getting stable p50/p95
            iters = args.iterations
            warm = args.warmup
            if tool == "ocr":
                iters = min(args.iterations, 6)
                warm = max(1, min(args.warmup, 2))
            results.append(run_case(client, label, tool, tool_args, warm, iters))

        summary = {
            "version": doc.get("version"),
            "macos_version": doc.get("macos_version"),
            "arch": doc.get("arch"),
            "screen_recording": has_sr,
            "benchmarks": results,
        }
        if args.json:
            print(json.dumps(summary, indent=2))
            return

        print(f"computer-use-mac {summary['version']} benchmark ({summary['arch']}, macOS {summary['macos_version']})")
        header = f"{'Benchmark':<34} {'Min(ms)':>8} {'p50(ms)':>8} {'p95(ms)':>8} {'Max(ms)':>8} {'Wire(B)':>10} {'Struct(B)':>10}"
        print(header)
        print("-" * len(header))
        for r in results:
            print(
                f"{r['name']:<34} {r['min_ms']:>8.2f} {r['p50_ms']:>8.2f} {r['p95_ms']:>8.2f} "
                f"{r['max_ms']:>8.2f} {r['wire_bytes']:>10d} {r['structured_bytes']:>10d}"
            )
    finally:
        if fixture_proc is not None and fixture_proc.poll() is None:
            fixture_proc.terminate()
            try:
                fixture_proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                fixture_proc.kill()
                fixture_proc.wait(timeout=2)
        client.close()


if __name__ == "__main__":
    main()
