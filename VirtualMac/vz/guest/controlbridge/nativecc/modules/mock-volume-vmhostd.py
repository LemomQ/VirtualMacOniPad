#!/usr/bin/env python3
"""mock-volume-vmhostd.py - mock unix-socket control-bridge daemon for volume.

Serves only the volume ops used by the nativecc volume module tests:

  {"op":"volume.get"}                  -> {"value":<0..1>,"muted":<bool>}
  {"op":"volume.set","value":0.5}      -> {"value":0.5,"muted":<bool>}
  {"op":"volume.set","muted":true}     -> {"value":<current>,"muted":true}

Every request line is appended to --log as one JSON object per line:
  {"raw":"<line>","op":"volume.set","value":0.5,"muted":true}

Options:
  --socket PATH        unix socket to create (required)
  --log PATH           JSONL request log
  --ready-file PATH    created once the listener is ready
  --initial F          initial volume (default 0.5)
  --initial-muted      start muted
  --quiet              no startup line
"""

import argparse
import json
import os
import signal
import socket
import sys
import threading


class MockVolumeDaemon:
    def __init__(self, socket_path, log_path, initial, muted):
        self.socket_path = socket_path
        self.log_path = log_path
        self.value = float(initial)
        self.muted = bool(muted)
        self.lock = threading.Lock()
        self.stop = False
        self.sock = None
        self.log_file = None

    def record(self, raw, op, value=None, muted=None):
        if self.log_file is None:
            return
        entry = {"raw": raw, "op": op}
        if value is not None:
            entry["value"] = value
        if muted is not None:
            entry["muted"] = muted
        self.log_file.write(json.dumps(entry) + "\n")
        self.log_file.flush()

    def handle(self, raw):
        try:
            request = json.loads(raw)
        except ValueError:
            return {"error": "bad_json"}
        if not isinstance(request, dict):
            return {"error": "bad_json"}
        op = request.get("op")
        if op == "volume.get":
            self.record(raw, op)
            with self.lock:
                return {"value": self.value, "muted": self.muted}
        if op == "volume.set":
            value = request.get("value")
            muted = request.get("muted")
            self.record(raw, op,
                        value if isinstance(value, (int, float)) else None,
                        muted if isinstance(muted, bool) else None)
            numeric_muted = None
            if isinstance(muted, bool):
                numeric_muted = muted
            elif isinstance(muted, (int, float)) and muted in (0, 1):
                # NSJSONSerialization may encode an NSNumber-based BOOL as 1/0.
                numeric_muted = bool(muted)
            with self.lock:
                if isinstance(value, (int, float)):
                    self.value = max(0.0, min(1.0, float(value)))
                if numeric_muted is not None:
                    self.muted = numeric_muted
                return {"value": self.value, "muted": self.muted}
        self.record(raw, op if isinstance(op, str) else "?")
        return {"error": "unknown_op"}

    def serve(self, conn):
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
                    reply = self.handle(line.decode("utf-8", "replace"))
                    conn.sendall((json.dumps(reply, separators=(",", ":")) +
                                  "\n").encode())
        except (OSError, socket.timeout):
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def run(self):
        if self.log_path:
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
        while not self.stop:
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self.serve, args=(conn,), daemon=True).start()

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
    parser.add_argument("--ready-file", default="")
    parser.add_argument("--initial", type=float, default=0.5)
    parser.add_argument("--initial-muted", action="store_true")
    parser.add_argument("--quiet", action="store_true")
    args = parser.parse_args()

    daemon = MockVolumeDaemon(args.socket, args.log, args.initial,
                              args.initial_muted)

    def on_signal(signum, frame):
        daemon.shutdown()
        sys.exit(0)

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)

    # Start the listener before announcing readiness so clients never race the
    # socket creation (run() blocks, so bind/listen happen through a thread).
    thread = threading.Thread(target=daemon.run, daemon=True)
    thread.start()
    for _ in range(500):
        if os.path.exists(args.socket):
            break
        threading.Event().wait(0.01)
    if args.ready_file:
        with open(args.ready_file, "w", encoding="utf-8") as handle:
            handle.write("ready\n")
    if not args.quiet:
        print(f"mock-volume-vmhostd: listening on {args.socket}", file=sys.stderr)
    while thread.is_alive():
        thread.join(timeout=0.5)


if __name__ == "__main__":
    main()
