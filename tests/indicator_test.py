"""Tests for the companion computer-use-mac-indicator overlay process."""

import json
import os
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path


def resolve_binary() -> Path:
    if len(sys.argv) > 1:
        return Path(sys.argv[1]).resolve()
    root = Path(__file__).resolve().parent.parent
    return root / "build" / "computer-use-mac-indicator"


def check(condition: bool, message: str) -> None:
    print(("ok   " if condition else "FAIL ") + message)
    if not condition:
        raise SystemExit(1)


def wait_for_socket(path: Path, proc: subprocess.Popen, timeout: float = 5.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            stderr = proc.stderr.read() if proc.stderr else ""
            raise RuntimeError(f"indicator exited early ({proc.returncode}): {stderr}")
        if path.exists():
            mode = os.lstat(path).st_mode
            if stat.S_ISSOCK(mode):
                return
        time.sleep(0.02)
    raise TimeoutError(f"indicator socket did not appear at {path}")


def send_datagram(sock: socket.socket, target: str, payload: dict) -> None:
    data = json.dumps(payload).encode("utf-8")
    sock.sendto(data, target)


def recv_json(sock: socket.socket, timeout: float = 1.0) -> tuple[dict, float]:
    sock.settimeout(timeout)
    started = time.monotonic()
    raw, _ = sock.recvfrom(65536)
    elapsed_ms = (time.monotonic() - started) * 1000.0
    return json.loads(raw.decode("utf-8")), elapsed_ms


def test_cli_flags(binary: Path) -> None:
    help_res = subprocess.run([str(binary), "--help"], capture_output=True, text=True, timeout=5)
    check(help_res.returncode == 0 and "--socket" in help_res.stdout, "--help prints usage and exits 0")

    bad_res = subprocess.run([str(binary), "--not-a-real-flag"], capture_output=True, text=True, timeout=5)
    check(bad_res.returncode == 2, "unknown flag exits with status 2")


def test_explicit_socket_lifecycle(binary: Path) -> None:
    with tempfile.TemporaryDirectory(prefix="cuind-") as tmpdir:
        base = Path(tmpdir)
        ind_dir = base / "d"
        ind_sock = ind_dir / "ind.sock"
        reply_sock_path = base / "rep.sock"

        check(len(str(ind_sock).encode("utf-8")) < 100, f"indicator sun_path < 100 bytes ({len(str(ind_sock))})")
        check(len(str(reply_sock_path).encode("utf-8")) < 100, f"reply sun_path < 100 bytes ({len(str(reply_sock_path))})")

        reply_sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        reply_sock.bind(str(reply_sock_path))

        env = os.environ.copy()
        env["COMPUTER_USE_MAC_INDICATOR_HIDE_TEXT"] = "1"
        proc = subprocess.Popen(
            [str(binary), "--socket", str(ind_sock), "--agent", "TestAgent"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        try:
            wait_for_socket(ind_sock, proc)

            dir_mode = stat.S_IMODE(os.lstat(ind_dir).st_mode)
            sock_mode = stat.S_IMODE(os.lstat(ind_sock).st_mode)
            check(dir_mode == 0o700, f"socket parent directory is 0700 (got {oct(dir_mode)})")
            check(sock_mode == 0o600, f"socket file is 0600 (got {oct(sock_mode)})")

            # Ping check
            send_datagram(reply_sock, str(ind_sock), {"type": "ping", "id": "p1", "reply_to": str(reply_sock_path)})
            pong, ping_ms = recv_json(reply_sock, timeout=1.0)
            check(pong.get("type") == "pong" and pong.get("id") == "p1" and pong.get("pid") == proc.pid,
                  f"ping/pong handshake works ({ping_ms:.1f}ms)")

            # Action datagrams: click, drag, key, typing
            send_datagram(reply_sock, str(ind_sock), {
                "type": "action",
                "tool": "click",
                "label": "Save button",
                "x": 240,
                "y": 180,
            })
            send_datagram(reply_sock, str(ind_sock), {
                "type": "action",
                "tool": "drag",
                "label": "Slider",
                "start_x": 240,
                "start_y": 180,
                "end_x": 420,
                "end_y": 260,
            })
            send_datagram(reply_sock, str(ind_sock), {
                "type": "action",
                "tool": "press_key",
                "key": "cmd+k",
            })
            send_datagram(reply_sock, str(ind_sock), {
                "type": "action",
                "tool": "type_text",
                "text": "sensitive-input",
                "text_len": 15,
            })
            time.sleep(0.05)
            check(proc.poll() is None, "indicator stays running after action messages")

            # Capture handshake latency test (3 rounds)
            latencies = []
            for idx in range(3):
                cap_id = f"cap-{idx}"
                started = time.monotonic()
                send_datagram(reply_sock, str(ind_sock), {
                    "type": "capture_begin",
                    "id": cap_id,
                    "reply_to": str(reply_sock_path),
                })
                ack, _ = recv_json(reply_sock, timeout=1.0)
                rtt_ms = (time.monotonic() - started) * 1000.0
                latencies.append(rtt_ms)
                check(ack.get("type") == "capture_ack" and ack.get("id") == cap_id,
                      f"capture_begin -> capture_ack round {idx} matches id ({rtt_ms:.2f}ms)")
                check(rtt_ms < 50.0, f"capture_ack latency < 50ms ({rtt_ms:.2f}ms)")
                send_datagram(reply_sock, str(ind_sock), {"type": "capture_end", "id": cap_id})
                time.sleep(0.02)

            # Idle debounce and clean shutdown
            send_datagram(reply_sock, str(ind_sock), {"type": "idle"})
            time.sleep(0.08)
            send_datagram(reply_sock, str(ind_sock), {"type": "shutdown"})
            rc = proc.wait(timeout=3.0)
            check(rc == 0, f"shutdown exits cleanly with status 0 (got {rc})")
            check(not ind_sock.exists(), "socket file removed on clean shutdown")
        finally:
            reply_sock.close()
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=2.0)


def test_default_socket_and_sigterm(binary: Path) -> None:
    with tempfile.TemporaryDirectory(prefix="cutmp-") as tmpdir:
        uid = os.getuid()
        expected_dir = Path(tmpdir) / f"cu-mac-{uid}"
        expected_sock = expected_dir / "ind.sock"
        reply_sock_path = Path(tmpdir) / "r.sock"

        check(len(str(expected_sock).encode("utf-8")) < 100,
              f"default sun_path < 100 bytes ({len(str(expected_sock))})")

        reply_sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        reply_sock.bind(str(reply_sock_path))

        env = os.environ.copy()
        env["TMPDIR"] = tmpdir
        env.pop("COMPUTER_USE_MAC_INDICATOR_SOCKET", None)

        proc = subprocess.Popen(
            [str(binary)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        try:
            wait_for_socket(expected_sock, proc)
            dir_mode = stat.S_IMODE(os.lstat(expected_dir).st_mode)
            check(dir_mode == 0o700, f"default socket dir is 0700 (got {oct(dir_mode)})")

            started = time.monotonic()
            send_datagram(reply_sock, str(expected_sock), {
                "type": "capture_begin",
                "id": "def-1",
                "reply_to": str(reply_sock_path),
            })
            ack, _ = recv_json(reply_sock, timeout=1.0)
            rtt_ms = (time.monotonic() - started) * 1000.0
            check(ack == {"type": "capture_ack", "id": "def-1"} and rtt_ms < 50.0,
                  f"default socket capture handshake succeeds ({rtt_ms:.2f}ms)")

            proc.send_signal(signal.SIGTERM)
            rc = proc.wait(timeout=3.0)
            check(rc == 0, f"SIGTERM exits cleanly with status 0 (got {rc})")
            check(not expected_sock.exists(), "default socket removed on SIGTERM")
        finally:
            reply_sock.close()
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=2.0)


def main() -> None:
    binary = resolve_binary()
    check(binary.is_file(), f"indicator binary exists at {binary}")
    test_cli_flags(binary)
    test_explicit_socket_lifecycle(binary)
    test_default_socket_and_sigterm(binary)
    print("ALL INDICATOR TESTS PASSED")


if __name__ == "__main__":
    main()
