#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
#
# Stream the guest console over a Unix socket, and send the case input.
#
# The controller starts QEMU with a socket chardev in server mode. This client
# connects and copies every byte the guest writes to the serial log. It sends
# the input fixture once the guest prints the case begin record. A missing or
# empty fixture sends nothing, so a case that reads input fails at the deadline.
#
# Usage: tests/serial-client.py --socket PATH --log PATH [--input PATH]

import argparse
import socket
import sys
import time

# Seconds to reach the QEMU socket, and seconds of silence before the client stops.
CONNECT_TIMEOUT = 10.0
IDLE_TIMEOUT = 120.0
# The client sends the input after the guest prints this record.
MARKER = b"KTEST BEGIN"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--socket", required=True)
    parser.add_argument("--log", required=True)
    parser.add_argument("--input", default="")
    args = parser.parse_args()

    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    deadline = time.monotonic() + CONNECT_TIMEOUT
    while True:
        try:
            sock.connect(args.socket)
            break
        except OSError:
            if time.monotonic() >= deadline:
                return 1
            time.sleep(0.05)

    payload = b""
    if args.input:
        try:
            with open(args.input, "rb") as handle:
                payload = handle.read()
        except OSError:
            payload = b""

    seen = b""
    sent = False
    last = time.monotonic()
    sock.settimeout(1.0)
    with open(args.log, "wb") as log:
        while True:
            try:
                data = sock.recv(4096)
            except socket.timeout:
                data = None
            if data:
                log.write(data)
                log.flush()
                last = time.monotonic()
                seen = (seen + data)[-4096:]
                if not sent and MARKER in seen:
                    if payload:
                        sock.sendall(payload)
                    sent = True
            elif data == b"":
                break
            if time.monotonic() - last > IDLE_TIMEOUT:
                break
    sock.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
