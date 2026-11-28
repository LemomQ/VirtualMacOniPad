#!/usr/bin/env python3
"""mock-vmhostd.py - deterministic mock of the vmhostd unix control socket.

Used by test-nativecc.py so the nativecc.dylib tests never touch the real
vmhostd (and therefore never touch the live iPad).  Implements only the
brightness ops of the fixed control-bridge protocol:

  request  {"op":"brightness.get"}              -> {"value":<current>}
  request  {"op":"brightness.set","value":0.4}  -> {"value":0.4,"requested":0.4}
  request  {"op":"ping"}                        -> {"ok":true}

Every received line is appended to --log as one JSON object per line:
  {"raw":"<request line>","op":"brightness.set","value":0.4}

Options:
  --socket PATH   unix socket to create (required)
  --log PATH      JSONL request log (required unless --no-log)
  --initial F     initial brightness value (default 0.5)
  --no-log        do not write the request log
  --ready-file PATH  create this file once the listener is ready
  --quiet         do not print startup/shutdown lines
"""

import argparse
import json
import os
import signal
import socket
import sys
import threading

DEFAULT_INITIAL = 0.5


class MockDaemon:
    def __init__(self, socket_path, log_path, initial, no_log):
        self.socket_path = socket_path
        self.log_path = log_path
        self.no_log = no_log
        self.value = float(initial)
        self.lock = threading.Lock()
        self.stop = False
        self.sock = None
        self.log_file = None

    def log_request(self, raw, op, value=None):
        if self.no_log:
            return
        if self.log_file is None:
            return
        record = {"raw": raw, "op": op}
        if value is not None:
            record["value"] = value
        self.log_file.write(json.dumps(record) + "\n")
        self.log_file.flush()

    def handle_line(self, raw):
        try:
            request = json.loads(raw)
        except ValueError:
            return {"error": "bad_json"}
        if not isinstance(request, dict):
            return {"error": "bad_json"}
        op = request.get("op")
        if not isinstance(op, str):
            return {"error": "bad_json"}
        if op == "brightness.get":
            self.log_request(raw, op)
            with self.lock:
                return {"value": self.value}
        if op == "brightness.set":
            value = request.get("value")
            self.log_request(raw, op, value)
            if not isinstance(value, (int, float)):
                return {"error": "bad_request"}
            with self.lock:
                self.value = float(value)
                return {"value": self.value, "requested": float(value)}
        if op == "ping":
            self.log_request(raw, op)
            return {"ok": True}
        self.log_request(raw, op)
        return {"error": "unknown_op"}

    def serve_client(self, conn):
        try:
            conn.settimeout(10.0)
            pending = b""
            while not self.stop:
                chunk = conn.recv(4096)
                if not chunk:
                    return
                pending += chunk
                while b"\n" in pending:
                    line, pending = pending.split(b"\n", 1)
                    line = line.rstrip(b"\r")
                    if not line:
                        continue
                    raw = line.decode("utf-8", "replace")
                    reply = self.handle_line(raw)
                    conn.sendall((json.dumps(reply, separators=(",", ":")) + "\n").encode())
        except (OSError, socket.timeout):
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def run(self):
        if self.log_path and not self.no_log:
            self.log_file = open(self.log_path, "a", encoding="utf-8")
        try:
            os.unlink(self.socket_path)
        except FileNotFoundError:
            pass
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(self.socket_path)
        os.chmod(self.socket_path, 0o666)
        self.sock.listen(16)
        self.sock.settimeout(0.2)
        if self.ready_path:
            with open(self.ready_path, "w", encoding="utf-8") as handle:
                handle.write("ready\n")
        while not self.stop:
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self.serve_client, args=(conn,), daemon=True).start()

    def shutdown(self):
        self.stop = True
        try:
            if self.sock is not None:
                self.sock.close()
        except OSError:
            pass
        try:
            os.unlink(self.socket_path)
        except FileNotFoundError:
            pass
        if self.log_file is not None:
            self.log_file.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--socket", required=True)
    parser.add_argument("--log", default="")
    parser.add_argument("--initial", type=float, default=DEFAULT_INITIAL)
    parser.add_argument("--no-log", action="store_true")
    parser.add_argument("--ready-file", default="")
    parser.add_argument("--quiet", action="store_true")
    args = parser.parse_args()

    daemon = MockDaemon(args.socket, args.log, args.initial, args.no_log)
    # --ready-file is read by run(); keep it on the instance without widening __init__.
    daemon.ready_path = args.ready_file

    def on_signal(signum, frame):
        daemon.shutdown()
        sys.exit(0)

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)
    if not args.quiet:
        print(f"mock-vmhostd: listening on {args.socket} (initial {args.initial})",
              file=sys.stderr)
    daemon.run()


if __name__ == "__main__":
    main()
