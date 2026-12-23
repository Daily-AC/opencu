#!/usr/bin/env python3
"""Exercise the real Swift stdio loop with a headless, deliberately pending wait."""

import json
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import time


def worker():
    for line in sys.stdin:
        request = json.loads(line)
        method = request["method"]
        if method == "wait_for_change":
            Path("pending").touch()
            continue
        if method == "agent_desktop_cancel":
            Path("cancelled").write_text(request["params"]["requestID"])
            continue
        if method == "agent_desktop_start":
            result = {"state": "running", "ready": True, "stoppedByPerson": False, "parentLocked": False}
        else:
            assert method == "get_app_state"
            result = {"app": {"id": "fixture"}, "text": "Waiting"}
        print(json.dumps({"id": request["id"], "result": result}), flush=True)
    Path("closed").touch()


def exercise(server, drain):
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        backend = root / "worker"
        backend.write_bytes(Path(__file__).read_bytes())
        backend.chmod(0o700)
        with subprocess.Popen([server, "--test-fake-backend", str(backend)], cwd=root,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as client:
            def send(index, method, **params):
                frame = {"jsonrpc": "2.0", "id": index, "method": method, "params": params}
                client.stdin.write(json.dumps(frame).encode() + b"\n")
                client.stdin.flush()

            try:
                send(1, "tools/call", name="agent_desktop", arguments={"action": "start"})
                assert not json.loads(client.stdout.readline())["result"].get("isError")
                send(2, "tools/call", name="get_app_state", arguments={"app": "fixture"})
                assert not json.loads(client.stdout.readline())["result"].get("isError")
                send(3, "tools/call", name="wait_for_change",
                     arguments={"app": "fixture", "textAppears": ["missing"], "timeoutMs": 30000})
                deadline = time.monotonic() + 3
                while not (root / "pending").exists():
                    assert time.monotonic() < deadline
                    time.sleep(0.01)

                # Catalog replies exceed the pipe capacity. A blocked synchronous
                # write must not prevent stdin EOF from reaching the active wait.
                ids = range(4, 24)
                for index in ids:
                    send(index, "tools/list")
                assert select.select([client.stdout], [], [], 3)[0]
                time.sleep(0.55)
                assert client.poll() is None and not (root / "cancelled").exists()
                if drain:
                    # An open but slow reader must get every complete response.
                    for index in ids:
                        reply = json.loads(client.stdout.readline())
                        assert reply["id"] == index and reply["result"]["tools"]
                client.stdin.close()
                assert client.wait(timeout=4) == 0
                assert (root / "cancelled").read_text() == "3"
                assert (root / "closed").exists()
            finally:
                # Drain even on a regression so a blocked process can clean up.
                client.stdin.close()
                client.stdout.read()


if __name__ == "__main__":
    if sys.argv[1] == "serve":
        worker()
    else:
        for draining in (False, True):
            exercise(sys.argv[1], draining)
        print("Swift MCP pending wait cancelled on EOF with blocked output and a slow reader")
