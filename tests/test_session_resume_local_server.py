"""A browser comes back only once the page of this PC that it opens is served (2026-12-27).

After the planned reboot the browser started 20 s before the board on port
8786 and kuhy found "Unable to connect" on his screen.
"""

from __future__ import annotations

import socket
import threading
import time

from _session_resume_io import wait_for_local_server


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def test_it_waits_until_the_server_is_up() -> None:
    port = free_port()
    server = socket.socket()
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)

    def serve() -> None:
        server.bind(("127.0.0.1", port))
        server.listen()

    late = threading.Timer(0.3, serve)
    late.start()
    start = time.monotonic()
    try:
        assert wait_for_local_server(["/bin/browser", f"http://127.0.0.1:{port}/"], limit=10, every=0.02)
        assert time.monotonic() - start >= 0.25
    finally:
        late.join()
        server.close()


def test_a_server_that_never_comes_does_not_hold_the_window_back_for_good() -> None:
    assert not wait_for_local_server(["/bin/browser", f"http://localhost:{free_port()}"], limit=0.1, every=0.02)


def test_other_command_lines_do_not_wait() -> None:
    start = time.monotonic()
    assert wait_for_local_server(["/bin/browser", "https://example.com:8786/", "--port=1"], limit=5)
    assert time.monotonic() - start < 1
