#!/usr/bin/env python3
"""Check how the rewriter connects to its PostgREST: kept-alive connections, a followed address.

    hafah_rewriter_upstream.py OUT_DIR

Runs the rewriter (.aidev/hafah_rewriter.py) with its upstream written as a name, as the image
has `hafah-postgrest`, resolved through a DNS server of this script's on loopback. Behind that
name are stand-ins for PostgREST: HTTP/1.1 servers answering every request with their own name,
on loopback addresses other than 127.0.0.1 and one port, as a recreated container keeps its
port and gets a new address. Two checks:

  - burst     BURST_REQUESTS sequential requests through the rewriter all answer 200, its log
              has no `Address not available`, and the sockets to the PostgREST port afterwards,
              established or in TIME_WAIT, are at most MAX_UPSTREAM_SOCKETS (the keepalive
              pool, worker_processes x balancer_keepalive), not one per request. Over loopback
              the kernel reuses TIME_WAIT ports, so the 200s alone would not show the pool.
  - recreate  the stand-in is stopped, its connections closed, another started at a new
              address and the name pointed at it: the rewriter, not restarted, answers from
              the new one within RECREATE_TIMEOUT_S.

Writes OUT_DIR/rewriter-upstream.xml (one junit case per check) and the rewriter's log beside
it, and exits non-zero when a check fails.
"""
import contextlib
import http.client
import http.server
import json
import os
import socket
import struct
import subprocess
import sys
import threading
import time
from collections import Counter
from collections.abc import Callable
from typing import TextIO
from urllib.parse import urlsplit

import hafah_rewriter
from postgrest import free_port

HERE = os.path.dirname(os.path.abspath(__file__))
BURST_REQUESTS = 30_000
MAX_UPSTREAM_SOCKETS = 5 * 32
RECREATE_TIMEOUT_S = 20
_NAME = "hafah-postgrest"
_FIRST, _SECOND = "127.0.0.2", "127.0.0.3"
# /proc/net/tcp's st column.
_ESTABLISHED, _TIME_WAIT = "01", "06"


class _Dns:
    """A DNS server on loopback answering every A query with `address`."""

    def __init__(self, address: str) -> None:
        self.address = address
        self._sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self._sock.bind(("127.0.0.1", 0))
        self.server = f"127.0.0.1:{self._sock.getsockname()[1]}"
        threading.Thread(target=self._serve, daemon=True).start()

    def _serve(self) -> None:
        while True:
            try:
                query, client = self._sock.recvfrom(512)
            except OSError:
                return
            end = query.index(b"\0", 12) + 5
            answer = struct.pack(">HHHIH4s", 0xC00C, 1, 1, 0, 4, socket.inet_aton(self.address))
            header = query[:2] + struct.pack(">HHHHH", 0x8180, 1, 1, 0, 0)
            self._sock.sendto(header + query[12:end] + answer, client)

    def close(self) -> None:
        self._sock.close()


class _Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True
    server: "_Backend"

    def _answer(self) -> None:
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        body = json.dumps({"backend": self.server.name}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_POST = _answer

    def log_message(self, format: str, *args: object) -> None:
        pass


class _Backend(http.server.ThreadingHTTPServer):
    """A PostgREST stand-in; stop() closes its kept-alive connections too, as a removed container does."""

    daemon_threads = True

    def __init__(self, name: str, address: str, port: int) -> None:
        super().__init__((address, port), _Handler)
        self.name = name
        self._connections: set[socket.socket] = set()
        threading.Thread(target=self.serve_forever, daemon=True).start()

    def get_request(self) -> tuple[socket.socket, object]:
        conn, client = super().get_request()
        self._connections.add(conn)
        return conn, client

    def stop(self) -> None:
        self.shutdown()
        self.server_close()
        for conn in self._connections:
            with contextlib.suppress(OSError):
                conn.shutdown(socket.SHUT_RDWR)


def _sockets(port: int) -> Counter[str]:
    """Sockets of this network namespace with `port` at either end, by /proc/net/tcp state."""
    states: Counter[str] = Counter()
    for table in ("/proc/net/tcp", "/proc/net/tcp6"):
        with contextlib.suppress(FileNotFoundError), open(table) as rows:
            next(rows)
            for row in rows:
                local, remote, state = row.split()[1:4]
                if port in (int(local.rsplit(":", 1)[1], 16), int(remote.rsplit(":", 1)[1], 16)):
                    states[state] += 1
    return states


def _get(conn: http.client.HTTPConnection, path: str) -> tuple[int, bytes]:
    conn.request("GET", path)
    resp = conn.getresponse()
    return resp.status, resp.read()


def _burst(rewriter: str, port: int, log_path: str) -> None:
    target = urlsplit(rewriter)
    conn = http.client.HTTPConnection(target.netloc, timeout=30)
    statuses: Counter[int] = Counter()
    try:
        for _ in range(BURST_REQUESTS):
            statuses[_get(conn, "/version")[0]] += 1
    finally:
        conn.close()
    sockets = _sockets(port)
    with open("/proc/sys/net/ipv4/ip_local_port_range") as ports:
        port_range = " ".join(ports.read().split())
    print(f"burst: {BURST_REQUESTS} requests, statuses {dict(statuses)}, ip_local_port_range {port_range}, "
          f"sockets to port {port}: {sockets[_ESTABLISHED]} established, {sockets[_TIME_WAIT]} in TIME_WAIT")
    if statuses[200] != BURST_REQUESTS:
        raise AssertionError(f"not every request answered 200: {dict(statuses)}")
    with open(log_path, errors="replace") as log:
        if "Address not available" in log.read():
            raise AssertionError(f"the rewriter logged `Address not available`; see {log_path}")
    upstream = sockets[_ESTABLISHED] + sockets[_TIME_WAIT]
    if upstream > MAX_UPSTREAM_SOCKETS:
        raise AssertionError(f"{upstream} sockets to the PostgREST port after the burst, more than the "
                             f"keepalive pool's {MAX_UPSTREAM_SOCKETS}: connections are not reused")


def _recreate(rewriter: str, dns: _Dns, first: _Backend, port: int) -> None:
    target = urlsplit(rewriter)
    first.stop()
    second = _Backend("second", _SECOND, port)
    try:
        dns.address = _SECOND
        t0 = time.monotonic()
        last: tuple[int, bytes] = (0, b"")
        while time.monotonic() - t0 < RECREATE_TIMEOUT_S:
            conn = http.client.HTTPConnection(target.netloc, timeout=10)
            try:
                last = _get(conn, "/version")
            finally:
                conn.close()
            if last[0] == 200 and json.loads(last[1]) == {"backend": "second"}:
                print(f"recreate: answered from {_SECOND} after {time.monotonic() - t0:.1f}s")
                return
            time.sleep(0.2)
        raise AssertionError(f"no answer from the PostgREST recreated at {_SECOND} within "
                             f"{RECREATE_TIMEOUT_S}s; last {last[0]} {last[1][:200]!r}")
    finally:
        second.stop()


def _run(tsv: TextIO, name: str, check: Callable[[], None]) -> bool:
    """Run `check` as junit case `name`; whether it passed."""
    t0 = time.monotonic()
    try:
        check()
    except AssertionError as err:
        message = str(err).replace("\t", " ").replace("\n", " ")[:300]
        print(f"FAIL {name}: {message}")
        tsv.write(f"case\t{name}\tfail\t{time.monotonic() - t0:.3f}\t{message}\n")
        return False
    print(f"ok   {name}")
    tsv.write(f"case\t{name}\tpass\t{time.monotonic() - t0:.3f}\t\n")
    return True


def main(out: str) -> int:
    os.makedirs(out, exist_ok=True)
    cases = os.path.join(out, "rewriter-upstream.tsv")
    log_path = os.path.join(out, "openresty-rewriter-upstream.log")
    port = free_port()
    dns = _Dns(_FIRST)
    first = _Backend("first", _FIRST, port)
    try:
        with hafah_rewriter.serving(f"http://{_NAME}:{port}", log_path, resolver=dns.server) as rewriter, \
                open(cases, "w") as tsv:
            passed = [_run(tsv, "burst", lambda: _burst(rewriter, port, log_path)),
                      _run(tsv, "recreate", lambda: _recreate(rewriter, dns, first, port))]
    finally:
        first.stop()
        dns.close()
    subprocess.run([sys.executable, os.path.join(HERE, "junit_cases.py"), os.path.join(out, "rewriter-upstream.xml"),
                    "rewriter-upstream", cases], check=True)
    return 0 if all(passed) else 1


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(f"usage: {sys.argv[0]} OUT_DIR")
    sys.exit(main(sys.argv[1]))
